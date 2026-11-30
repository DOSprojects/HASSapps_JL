"""
App health data.

Everything the supervisor needs to judge whether an app is healthy, kept per app in an `AppStats` that outlives app restarts.

Types:
- `StopType`: how a callback run ended: `StopOk`, `StopError`, `StopSoft`, `StopSilent` or `StopSpawn`. They differ in what is logged and counted.
- `CallbackStop`: exception that carries a `StopType`. An app throws it with `stop_callback(type, message)` to end its callback on purpose.
- `AppLockTimeout`: thrown when a callback keeps the app lock longer than a caller (stop, reload or restart) is willing to wait.
- `AppStats`: status, last heartbeat, last finished callback, last restart, restart backoff and counters of callback runs, in total, per day and per callback.

Helpers:
- `_record!`: count how a callback run ended.
- `_total`: sum of a counter table.
- `_lock_within`: take a lock for at most a timeout, so a hung callback cannot block a restart forever.

The supervisor (`app_health.jl`) reads and updates this data; `triggers.jl` records every callback run.
"""

# =============================================================================
# STOP TYPES
# =============================================================================

"How a callback run ended."
@enum StopType begin
    StopOk      # Normal end.
    StopError   # Failure; logged as an error.
    StopSoft    # Deliberate stop; logged as info.
    StopSilent  # Deliberate stop; not logged.
    StopSpawn   # Deliberate stop; the work continues in another task; not logged.
end

"""
Exception thrown by [`stop_callback`](@ref) to end a callback with a chosen `StopType`.

# Fields
- `type::StopType`: How the run is counted.
- `message::String`: Reason shown in the log.
"""
struct CallbackStop <: Exception
    type::StopType
    message::String
end

Base.showerror(io::IO, e::CallbackStop) = print(io, "CallbackStop(", e.type, "): ", e.message)

"""
End the running callback and count it as `type`. `StopError` is logged as an error and `StopSoft` as info.

# Arguments
- `type::StopType`: how the run is counted and logged.
- `message::AbstractString=""`: reason shown in the log.
"""
stop_callback(type::StopType, message::AbstractString = "") = throw(CallbackStop(type, String(message)))

"""
Return the [`CallbackStop`](@ref) that an exception which escaped a callback stands for, or `nothing` when it is a real error.
`_dispatch` uses it to log a deliberate stop by its type, without a stack trace. A module that has its own stop exception, like the steps, adds a method.
"""
callback_stop(e::CallbackStop) = e
callback_stop(::Any) = nothing

"""
Exception thrown when a running callback keeps the app lock longer than the caller waits.

# Fields
- `app::String`: App name.
- `seconds::Float64`: Seconds waited.
"""
struct AppLockTimeout <: Exception
    app::String
    seconds::Float64
end

Base.showerror(io::IO, e::AppLockTimeout) =
    print(io, "App ", e.app, " did not release its lock within ", e.seconds, "s")

# =============================================================================
# APP MONITOR
# =============================================================================

"""
Health data of one app; it outlives app restarts, so counters and backoff are kept.

# Fields
- `lock::ReentrantLock`: Protects all fields.
- `status::Symbol`: :stopped, :running, :restart_requested, :restarting, :restart_failed
- `stopinfo::String`: Why the last restart was requested or failed.
- `ts_heartbeat::Float64`: Time of the last `heartbeat!`.
- `ts_run::Float64`: End of the last callback run.
- `ts_restart::Float64`: Time of the last restart.
- `delay::Float64`: Current restart delay; 0 = preset.
- `restarts::Int`: Restarts so far.
- `counters::Dict{StopType,Int}`: Callback runs by how they ended.
- `daily_base::Dict{StopType,Int}`: Counters at the last midnight reset.
- `callbacks::Dict{String,Dict{StopType,Int}}`: Counters per callback name.
"""
mutable struct AppStats
    lock::ReentrantLock
    status::Symbol
    stopinfo::String
    ts_heartbeat::Float64
    ts_run::Float64
    ts_restart::Float64
    delay::Float64
    restarts::Int
    counters::Dict{StopType,Int}
    daily_base::Dict{StopType,Int}
    callbacks::Dict{String,Dict{StopType,Int}}
end

AppStats() = AppStats(
    ReentrantLock(),
    :stopped,
    "",
    0.0,
    0.0,
    0.0,
    0.0,
    0,
    Dict{StopType,Int}(),
    Dict{StopType,Int}(),
    Dict{String,Dict{StopType,Int}}(),
)

# =============================================================================
# HELPERS
# =============================================================================

"""
Count one callback run as `type`, for the app total and for `callback`, and stamp the end of the run.

# Arguments
- `m::AppStats`: stats of the app.
- `callback::AbstractString`: callback name.
- `type::StopType`: how the run ended.
"""
function _record!(m::AppStats, callback::AbstractString, type::StopType)
    lock(m.lock) do
        m.counters[type] = get(m.counters, type, 0) + 1
        per = get!(() -> Dict{StopType,Int}(), m.callbacks, callback)
        per[type] = get(per, type, 0) + 1
        m.ts_run = time()
    end
    return nothing
end

"Sum of all counts in `counters`."
_total(counters::Dict{StopType,Int}) = sum(values(counters); init = 0)

"""
Run `f` while holding lock `l`, but give up after `timeout` seconds (`nothing` waits forever).

# Arguments
- `f::Function`: function to run under the lock.
- `l::ReentrantLock`: lock to take.
- `timeout::Union{Real,Nothing}`: seconds to wait for the lock.
- `app::String`: app name used in the `AppLockTimeout` error.
"""
function _lock_within(f::Function, l::ReentrantLock, timeout::Union{Real,Nothing}, app::String)
    timeout === nothing && return lock(f, l)
    deadline = time() + timeout
    while !trylock(l)
        time() >= deadline && throw(AppLockTimeout(app, Float64(timeout)))
        sleep(0.05)
    end
    try
        return f()
    finally
        unlock(l)
    end
end
