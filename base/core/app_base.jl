"""
App types and the interface an app implements.

Everything an app file needs from the core to define an app. An app is a struct that subtypes `AbstractApp` and holds one field `ctx::AppContext`; the core creates the context and the app never builds it.

Types:
- `AbstractApp`, `AbstractTrigger`, `AbstractEngine`: supertypes that let the files below the core refer to each other without circular includes.
- `AppConfig`: per-app settings (log file, level and rotation, `heartbeat_timeout`, `lastrun_timeout`) returned by `app_config`; unset log limits fall back to `[logs]`.
- `AppContext`: per-app runtime state: name, engine, config, project store, lock, active flag, handles, free-form `state` and logger. `context(app)` returns it.

Hooks an app overrides:
- `initialize!(app)`: runs on start; register triggers here.
- `terminate!(app)`: runs on stop or reload; release what `initialize!` created.
- `app_config(::Type{<:AbstractApp})`: return an `AppConfig` for the app type.
- `app_counters(app)`: return `(; retry, reconn)`, the retry and reconnect counters of the app links for the health sensor.
- `app_names(app)`: return the names the app shows under in the health sensor; the default is the app file name.

The default hooks do nothing, so an app only overrides what it needs.
"""

# =============================================================================
# TYPES
# =============================================================================
"Supertype of all apps; a subtype has one field `ctx::AppContext` and overrides `initialize!` and `terminate!`."
abstract type AbstractApp end

"Supertype of triggers; a trigger describes when a callback runs."
abstract type AbstractTrigger end

"""
Supertype of triggers that fire at a local wall-clock time. A subtype only adds a `next_fire(trig, store, from)` method;
the core arms the timer, runs the callback and arms the next run.
"""
abstract type AbstractScheduledTrigger <: AbstractTrigger end

"Supertype of the engine, so `AppContext` can refer to it before `Engine` is defined."
abstract type AbstractEngine end

"""
Static configuration of one app type: its log file and level, rotation overrides and watchdog timeouts. Build it with the keyword constructor and return it from `app_config`.

# Fields
- `log_file::String`: log file under the project log directory; empty uses `<name>.log`.
- `log_level::LogLevel`: minimum level written to the app log.
- `log_size::Union{Nothing,Int}`: rotation size in bytes; `nothing` uses `[logs]`.
- `log_generations::Union{Nothing,Int}`: old log files kept; `nothing` uses `[logs]`.
- `heartbeat_timeout::Float64`: seconds without `heartbeat!` before a restart; 0 = off.
- `lastrun_timeout::Float64`: seconds without a finished callback before a restart; 0 = off.
- `settings::NamedTuple`: app-owned static settings.
- `commands::NamedTuple`: app command entities and related command settings.
- `monitor_prefix::String`: prefix for app monitor entities.
"""
struct AppConfig
    log_file::String
    log_level::LogLevel
    log_size::Union{Nothing,Int}
    log_generations::Union{Nothing,Int}
    heartbeat_timeout::Float64
    lastrun_timeout::Float64
    settings::NamedTuple
    commands::NamedTuple
    monitor_prefix::String
end

"""
Create an app configuration.

# Keywords
- `log_file::AbstractString=""`: log file under the project log directory; empty uses `<name>.log`.
- `log_level::Union{AbstractString,LogLevel}="INFO"`: minimum level written to the app log.
- `log_size::Union{Nothing,AbstractString}=nothing`: rotation size such as `"1.2MB"`; `nothing` uses `[logs]`.
- `log_generations::Union{Nothing,Integer}=nothing`: old log files kept; `nothing` uses `[logs]`.
- `heartbeat_timeout::Real=0`: seconds without `heartbeat!` before the supervisor restarts the app; 0 = off.
- `lastrun_timeout::Real=0`: seconds without a finished callback before a restart; 0 = off.
- `settings::NamedTuple=(;)`: app-owned static settings.
- `commands::NamedTuple=(;)`: app command entities and related command settings.
- `monitor_prefix::AbstractString=""`: prefix for app monitor entities.
"""
AppConfig(;
    log_file::AbstractString = "",
    log_level::Union{AbstractString,LogLevel} = "INFO",
    log_size::Union{Nothing,AbstractString} = nothing,
    log_generations::Union{Nothing,Integer} = nothing,
    heartbeat_timeout::Real = 0,
    lastrun_timeout::Real = 0,
    settings::NamedTuple = (;),
    commands::NamedTuple = (;),
    monitor_prefix::AbstractString = "",
) = AppConfig(
    String(log_file),
    _parse_level(log_level),
    isnothing(log_size) ? nothing : _parse_size(log_size),
    log_generations,
    Float64(heartbeat_timeout),
    Float64(lastrun_timeout),
    settings,
    commands,
    String(monitor_prefix),
)

"""
One registered trigger of an app, stored under `key` in `AppContext.handles`.

# Fields
- `key::String`: Name of the handle, unique per app.
- `trig::AbstractTrigger`: Trigger the handle was made for.
- `handle::Any`: Opaque value from `_create_handle`.
"""
mutable struct _TriggerHandle
    key::String
    trig::AbstractTrigger
    handle::Any
end

"""
Runtime data of one app instance; the layout stays stable so Revise can reload app code.

# Fields
- `name::String`: Registered app name.
- `engine::AbstractEngine`: Engine that owns the app.
- `config::AppConfig`: Static app configuration.
- `store::ProjectStore`: Paths and configuration shared with apps.
- `app_lock::ReentrantLock`: Held while a callback or `initialize!`/`terminate!` runs.
- `active::Bool`: False once the app stops; queued callbacks are skipped.
- `pending::Threads.Atomic{Int}`: Callbacks waiting for the lock.
- `handles::Dict{String,_TriggerHandle}`: Registered triggers by key.
- `state::Dict{Symbol,Any}`: Free-form storage for the app.
- `logger::AbstractLogger`: File logger of the app.
"""
mutable struct AppContext
    name::String
    engine::AbstractEngine
    config::AppConfig
    store::ProjectStore
    app_lock::ReentrantLock
    active::Bool
    pending::Threads.Atomic{Int}
    handles::Dict{String,_TriggerHandle}
    state::Dict{Symbol,Any}
    logger::AbstractLogger
end

AppContext(name::String, engine::AbstractEngine, config::AppConfig, store::ProjectStore) =
    AppContext(
        name,
        engine,
        config,
        store,
        ReentrantLock(),
        true,
        Threads.Atomic{Int}(0),
        Dict{String,_TriggerHandle}(),
        Dict{Symbol,Any}(),
        _app_logger(store, config, name),
    )

# =============================================================================
# APP INTERFACE
# =============================================================================
"Return the `AppContext` of an app."
context(app::AbstractApp) = app.ctx

"Return the current project local time of an app as ISO 8601 text, see `TimeUtil.localtime_iso`."
TimeUtil.localtime_iso(app::AbstractApp) = localtime_iso(context(app).store.local_time)

"Called once when the app starts or reloads. Register triggers here with `add_handle!`."
initialize!(::AbstractApp) = nothing

"Called when the app stops or reloads. Handles are removed afterwards, so only clean up other resources."
terminate!(::AbstractApp) = nothing

"Return configuration for an app type, including its required log directory."
app_config(::Type{<:AbstractApp}) = AppConfig()

"Retry and reconnect counters of the links of an app, shown in the health sensor; an app with links overrides this."
app_counters(::AbstractApp) = (; retry = 0, reconn = 0)

"Names under which an app shows in the health sensor; empty means the name of the app file. An app that drives several devices overrides this."
app_names(::AbstractApp) = String[]
