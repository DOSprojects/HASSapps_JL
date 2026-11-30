"""
Triggers and callback dispatch.

Defines what can make an app callback run, and how a callback is run once it fires. An app registers a trigger with `add_handle!`; the engine turns it into a listener, timer, schedule or task.

Trigger types:
- `TrigEvent`: every event with a given name. Events are published with `fire_event!` (see `engine.jl`); the trigger only listens.
- `TrigState`: `state_changed` of one entity, optionally only for a new value or a predicate.
- `TrigEvery` and `TrigAfter`: after a delay, then repeating or once.
- `TrigAt` and `TrigDaily`: once at a local time, and every day at a local time. They subtype `AbstractScheduledTrigger`; the `Sun` module adds `TrigSun` (sunrise and sunset) the same way, with a `next_fire` method.
- `TrigTask`: a long-running task with a cancel flag; `iscancelled` and `cancellable_sleep` let it end cleanly.

Callback dispatch:
- `_dispatch`: runs a callback under the app lock and the app logger, tracks it for the watchdog, and counts how it ended in the app monitor. A `CallbackStop`, or an exception that `callback_stop` maps to one (a step's `PipelineStop`), ends it on purpose; other exceptions are logged.
- `_create_handle` and `_cancel_handle`: one method per trigger type that creates and cancels the underlying listener, timer, schedule or task.
- `next_fire`, `_arm!`: compute the next local time of a schedule and arm its timer again after every run. `next_fire` is the extension point of a new wall-clock trigger.
- `_matches`: decides whether a trigger listens to an event.

Logging of exceptions:
- `log_backtrace` says whether a stack trace is logged for an exception type, and `_logged_exception` applies it.
"""

# =============================================================================
# TRIGGER TYPES
# =============================================================================

"""
Fires the callback for every event named `name`. Publish such an event with [`fire_event!`](@ref).

# Fields
- `name::String`: Event name to match.
"""
struct TrigEvent <: AbstractTrigger
    name::String
end

"""
Fires the callback when the state of `entity` changes, optionally only to a `new` value or predicate.
Callback data has "entity", "old", "new" and, when the source provides them, "attrs".

# Fields
- `entity::String`: Entity ID.
- `new::Any`: Required new value or predicate; `nothing` matches any change.
"""
struct TrigState <: AbstractTrigger
    entity::String
    new::Any
end

TrigState(entity::AbstractString; new = nothing) = TrigState(String(entity), new)

"""
Fires the callback after `delay` seconds, then every `interval` seconds.

# Fields
- `delay::Float64`: Seconds until the first run.
- `interval::Float64`: Seconds between runs.
"""
struct TrigEvery <: AbstractTrigger
    delay::Float64
    interval::Float64
end

"""
Fires the callback once after `delay` seconds.

# Fields
- `delay::Float64`: Seconds until the run.
"""
struct TrigAfter <: AbstractTrigger
    delay::Float64
end

"""
Runs the callback once in its own task, for long-running or blocking work. The callback should loop on
`cancellable_sleep(data, seconds)` or check `iscancelled(data)` so it ends when the handle is cancelled.
"""
struct TrigTask <: AbstractTrigger end

"""
Fires the callback once at local time `when`.

# Fields
- `when::DateTime`: Local date and time.
"""
struct TrigAt <: AbstractScheduledTrigger
    when::DateTime
end

"""
Fires the callback every day at local time `time`.

# Fields
- `time::Time`: Local time of day.
"""
struct TrigDaily <: AbstractScheduledTrigger
    time::Time
end

# =============================================================================
# DISPATCH
# =============================================================================

"""
Return `false` for exceptions whose stack trace adds nothing, so a failing app callback logs the error line only.
Add a method for an exception type of your own; the default is `true`.
"""
log_backtrace(::Exception) = true
log_backtrace(::CallbackStop) = false
log_backtrace(::AppLockTimeout) = false

# The `exception` log value for a failed callback: with its stack trace unless `log_backtrace(e)` is false.
_logged_exception(e, backtrace) = log_backtrace(e) ? (e, backtrace) : e

"""
Run `cb(app, data)` in a new task. Callbacks of one app never overlap and are skipped once the app stopped.
When `max_queued_per_app` callbacks of the app are already waiting, the new one is dropped.

# Arguments
- `app::AbstractApp`: app that owns the callback.
- `cb::Function`: callback to run.
- `data::Dict{String, Any}`: callback payload.
"""
function _dispatch(app::AbstractApp, cb::Function, data::Dict{String,Any})
    ctx = context(app)
    engine = ctx.engine
    limit = _engine_setting(engine, "max_queued_per_app", 50)
    if Threads.atomic_add!(ctx.pending, 1) >= limit
        Threads.atomic_sub!(ctx.pending, 1)
        @warn "App $(ctx.name) has $limit queued callbacks, event dropped"
        return nothing
    end
    Threads.@spawn try
            lock(ctx.app_lock) do
            ctx.active || return
            id = _track_start!(engine, ctx.name)
            type = StopOk
            try
                _with_app_logger(ctx) do
                    Base.invokelatest(cb, app, data)
                end
            catch e
                stop = callback_stop(e)
                if stop !== nothing
                    type = stop.type
                    type == StopError && @error "Callback of app $(ctx.name) stopped: $(stop.message)"
                    type == StopSoft && @info "Callback of app $(ctx.name) stopped: $(stop.message)"
                else
                    type = StopError
                    @error "Error in app $(ctx.name)" exception=_logged_exception(e, catch_backtrace())
                end
            finally
                _track_end!(engine, id)
            end
            entry = lock(() -> get(engine.apps, ctx.name, nothing), engine.engine_lock)
            entry === nothing || _record!(entry.stats, string(cb), type)
        end
    finally
        Threads.atomic_sub!(ctx.pending, 1)
    end
    return nothing
end

# =============================================================================
# HANDLES
# =============================================================================

# New trigger type: add a struct plus _create_handle/_cancel_handle (and _matches for bus-driven ones)
"""
Activate `trig` for `app` and return an opaque handle. Add a method for each new trigger type.

# Arguments
- `app::AbstractApp`: app that owns the trigger.
- `trig::AbstractTrigger`: trigger to activate.
- `cb::Function`: callback to run when the trigger fires.
"""
function _create_handle(app::AbstractApp, trig::Union{TrigEvent,TrigState}, cb::Function)
    engine = context(app).engine
    lock(engine.engine_lock) do
        id = (engine.next_id += 1)
        engine.listeners[id] = _Listener(id, trig, app, cb)
        return id
    end
end

"""
Deactivate a handle made by `_create_handle`. Add a method for each new trigger type.

# Arguments
- `app::AbstractApp`: app that owns the handle.
- `trig::AbstractTrigger`: trigger associated with the handle.
- `handle`: opaque handle to cancel.
"""
function _cancel_handle(app::AbstractApp, ::Union{TrigEvent,TrigState}, id::Int)
    engine = context(app).engine
    lock(() -> delete!(engine.listeners, id), engine.engine_lock)
    return nothing
end

"Create the timer of a repeating or delayed trigger."
_create_handle(app::AbstractApp, trig::TrigEvery, cb::Function) =
    Timer(_ -> _dispatch(app, cb, Dict{String,Any}()), trig.delay; interval = trig.interval)

"Create the timer of a one-shot delayed trigger."
_create_handle(app::AbstractApp, trig::TrigAfter, cb::Function) =
    Timer(_ -> _dispatch(app, cb, Dict{String,Any}()), trig.delay)

"Close the timer of a timer trigger."
_cancel_handle(::AbstractApp, ::Union{TrigEvery,TrigAfter}, t::Timer) = close(t)

# Wall-clock triggers re-arm themselves after each run, so DST and changing sun times are followed.
"""
Wall-clock trigger state: the pending timer and whether the handle was cancelled.

# Fields
- `timer::Union{Timer,Nothing}`: Timer for the next run.
- `cancelled::Bool`: No further runs once true.
"""
mutable struct _Scheduled
    timer::Union{Timer,Nothing}
    cancelled::Bool
end

"""
Local time of the next run of a wall-clock trigger after `from`. Add a method for each trigger type that subtypes
[`AbstractScheduledTrigger`](@ref); the `Sun` module does so for `TrigSun`.

# Arguments
- `trig::AbstractScheduledTrigger`: the trigger.
- `store::ProjectStore`: project configuration, for example the `[location]`.
- `from::DateTime`: local time after which the run must lie.
"""
function next_fire end

"Local time of the next run of `trig` after `from`."
function next_fire(trig::TrigAt, ::ProjectStore, from::DateTime)
    trig.when > from || error("TrigAt time $(trig.when) is in the past")
    return trig.when
end

"Local time of the next daily run after `from`."
function next_fire(trig::TrigDaily, ::ProjectStore, from::DateTime)
    t = DateTime(Date(from), trig.time)
    return t <= from ? t + Day(1) : t
end

"Start the timer for the next run of a wall-clock trigger; the timer arms the following run after it fired."
function _arm!(h::_Scheduled, app::AbstractApp, trig::AbstractScheduledTrigger, cb::Function, from::DateTime)
    h.cancelled && return nothing
    target = next_fire(trig, context(app).store, from)
    delay = max(Dates.value(target - now()) / 1000, 0.0)
    h.timer = Timer(delay) do _
        h.cancelled && return
        _dispatch(app, cb, Dict{String,Any}())
        # Start from a second later so an early timer cannot fire twice
        trig isa TrigAt || _arm!(h, app, trig, cb, now() + Second(1))
    end
    return nothing
end

"Create the handle of a wall-clock trigger and arm its first run."
function _create_handle(app::AbstractApp, trig::AbstractScheduledTrigger, cb::Function)
    h = _Scheduled(nothing, false)
    _arm!(h, app, trig, cb, now())
    return h
end

"Cancel a wall-clock trigger: no further runs."
function _cancel_handle(::AbstractApp, ::AbstractScheduledTrigger, h::_Scheduled)
    h.cancelled = true
    h.timer === nothing || close(h.timer)
    return nothing
end

"""
Task trigger state: the running task and its cancel flag.

# Fields
- `task::Union{Task,Nothing}`: Task running the callback.
- `cancel::Threads.Atomic{Bool}`: Set to request the callback to end.
"""
mutable struct _AppTask
    task::Union{Task,Nothing}
    cancel::Threads.Atomic{Bool}
end

"True once the task handle was cancelled; `data` is the callback payload of a `TrigTask`."
iscancelled(data::Dict{String,Any}) = data["cancel"][]

"""
Sleep up to `seconds`, waking early when cancelled. Returns `false` when cancelled.

# Arguments
- `data::Dict{String,Any}`: callback payload of a `TrigTask`.
- `seconds::Real`: time to sleep.
"""
function cancellable_sleep(data::Dict{String,Any}, seconds::Real)
    deadline = time() + seconds
    while time() < deadline
        iscancelled(data) && return false
        sleep(min(0.1, max(deadline - time(), 0.0)))
    end
    return !iscancelled(data)
end

"Run the callback of a task trigger in its own task with the cancel flag in the payload."
function _create_handle(app::AbstractApp, ::TrigTask, cb::Function)
    ctx = context(app)
    h = _AppTask(nothing, Threads.Atomic{Bool}(false))
    data = Dict{String,Any}("cancel" => h.cancel)
    h.task = Threads.@spawn try
        _with_app_logger(ctx) do
            Base.invokelatest(cb, app, data)
        end
    catch e
        @error "Task $cb of app $(ctx.name) failed" exception=_logged_exception(e, catch_backtrace())
    end
    return h
end

"Ask the task to end and wait up to `task_stop_seconds` for it; a task cannot be killed safely."
function _cancel_handle(app::AbstractApp, ::TrigTask, h::_AppTask)
    ctx = context(app)
    h.cancel[] = true
    limit = _engine_setting(ctx.engine, "task_stop_seconds", 5)
    if timedwait(() -> istaskdone(h.task), limit) == :timed_out
        @warn "Task of app $(ctx.name) did not stop within $(limit)s"
        throw(AppLockTimeout(ctx.name, Float64(limit)))
    end
    return nothing
end

"""
Return whether an event bus event fires the trigger; timers never match.

# Arguments
- `trig::AbstractTrigger`: trigger to test.
- `ev::EngineEvent`: event from the bus.
"""
_matches(trig::TrigEvent, ev::EngineEvent) = trig.name == ev.name
_matches(trig::TrigState, ev::EngineEvent) =
    ev.name == "state_changed" &&
    get(ev.data, "entity", nothing) == trig.entity &&
    (trig.new === nothing || _value_matches(trig.new, get(ev.data, "new", nothing)))
_matches(::AbstractTrigger, ::EngineEvent) = false

"Return whether the state value matches: a predicate must return `true` (one that throws counts as no match), any other value must be equal."
function _value_matches(want::Function, value)
    try
        return want(value) === true
    catch
        return false
    end
end
_value_matches(want, value) = value == want
