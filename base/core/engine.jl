"""
Engine runtime and event processing.

The engine is the hub of the framework: everything that happens is an `EngineEvent` on its bus, and apps and modules react to events through listeners.

Types:
- `EngineEvent`: message on the bus; `name` selects the listeners and `data` goes to the callback.
- `Engine`: event bus, entity state store, app registry and listener table. Create it with `Engine()`.
- `_Listener`, `_AppEntry`, `_RunningCallback`: listener table row, registered app and queued or running callback.

Functions:
- `fire_event!`: put an event on the bus. Modules such as `Hass` call it for incoming events.
- `start_engine!`: start the file watcher, callback watchdog and supervisor, then process events until the bus closes. It blocks, so run it in a task.
- `stop_engine!`: stop every app and close the bus. The engine cannot be restarted afterwards.
- `_engine_setting`: read a value from the `[engine]` table of the project config.
"""

# =============================================================================
# TYPES
# =============================================================================

"""
Message on the engine event bus: `name` selects listeners, `data` is passed to the callback.

# Fields
- `name::String`: Event name matched by listeners.
- `data::Dict{String,Any}`: Payload passed to the callback.
"""
struct EngineEvent
    name::String
    data::Dict{String,Any}
end

"""
Registered callback that belongs to an app and reacts to a specific trigger.

# Fields
- `id::Int`: Key in `Engine.listeners`.
- `trig::AbstractTrigger`: Trigger that selects events.
- `app::AbstractApp`: Owning app.
- `cb::Function`: Callback to run.
"""
struct _Listener
    id::Int
    trig::AbstractTrigger
    app::AbstractApp
    cb::Function
end

"""
Application registration data, including its source file and current runtime instance.

# Fields
- `type::Type`: App type.
- `config::AppConfig`: Static app configuration.
- `file::String`: Source file; empty for apps without a file.
- `mtime::Float64`: Modification time seen by the file watcher.
- `app::Union{AbstractApp,Nothing}`: Running instance; `nothing` when stopped.
- `ctx::Union{AppContext,Nothing}`: Context of the running instance.
- `stats::AppStats`: Health data that survives restarts.
"""
mutable struct _AppEntry
    type::Type
    config::AppConfig
    file::String
    mtime::Float64
    app::Union{AbstractApp,Nothing}
    ctx::Union{AppContext,Nothing}
    stats::AppStats
end

"""
Callback that is queued or running, tracked by the watchdog.

# Fields
- `app::String`: App name.
- `started::Float64`: Start time in seconds.
- `task::Task`: Task running the callback.
- `warned::Bool`: Slow-callback warning already logged.
"""
mutable struct _RunningCallback
    app::String
    started::Float64
    task::Task
    warned::Bool
end

"""
Event bus, state store, app registry and listener table. Create with `Engine()`.

# Fields
- `running::Bool`: Engine is currently processing events.
- `stopping::Bool`: `stop_engine!` has begun; new control, restart and auxiliary work is refused.
- `store::ProjectStore`: Paths and parsed configuration shared with apps.
- `apps::Dict{String,_AppEntry}`: Registered applications indexed by app name.
- `events::Channel{EngineEvent}`: Queue containing events waiting to be processed.
- `listeners::Dict{Int,_Listener}`: Active trigger listeners indexed by listener ID.
- `callbacks::Dict{Int,_RunningCallback}`: Callbacks currently running, indexed by ID.
- `next_id::Int`: Next ID assigned to a listener or running callback.
- `engine_lock::ReentrantLock`: Protects shared engine state.
- `shutdown_lock::ReentrantLock`: Serializes shutdown with control and restart operations.
- `file_watcher::Union{Task,Nothing}`: Background task that watches app files for changes.
- `callback_watch_task::Union{Task,Nothing}`: Background task that checks callbacks and watcher tasks.
- `health_task::Union{Task,Nothing}`: Background task that restarts stalled apps and publishes their status.
- `auxiliary_tasks::Set{Task}`: Engine-owned tasks that must finish during shutdown.
"""
mutable struct Engine <: AbstractEngine
    running::Bool
    stopping::Bool
    store::ProjectStore
    apps::Dict{String,_AppEntry}
    events::Channel{EngineEvent}
    listeners::Dict{Int,_Listener}
    callbacks::Dict{Int,_RunningCallback}
    next_id::Int
    engine_lock::ReentrantLock
    shutdown_lock::ReentrantLock
    file_watcher::Union{Task,Nothing}
    callback_watch_task::Union{Task,Nothing}
    health_task::Union{Task,Nothing}
    auxiliary_tasks::Set{Task}
end

Engine(store::ProjectStore = ProjectStore()) = Engine(
    false,                         # running
    false,                         # stopping
    store,                          # store
    Dict{String,_AppEntry}(),      # apps
    Channel{EngineEvent}(1000),    # events
    Dict{Int,_Listener}(),         # listeners
    Dict{Int,_RunningCallback}(),  # callbacks
    0,                             # next_id
    ReentrantLock(),               # engine_lock
    ReentrantLock(),               # shutdown_lock
    nothing,                       # file_watcher
    nothing,                       # callback_watch_task
    nothing,                       # health_task
    Set{Task}(),                   # auxiliary_tasks
)

"Return a value from the `[engine]` config table, or `default` when unset."
_engine_setting(engine::Engine, key::String, default) =
    get(get(engine.store.config, "engine", Dict{String,Any}()), key, default)

"""
Run `f` as a task that `stop_engine!` waits for. Nothing starts once the engine is stopping.

# Arguments
- `engine::Engine`: engine that owns the task.
- `f::Function`: work of the task.

# Returns
The task, or `nothing` when the engine is stopping.
"""
function _spawn_auxiliary!(engine::Engine, f::Function)
    lock(engine.shutdown_lock) do
        engine.stopping && return nothing
        task = Threads.@spawn try
            f()
        finally
            lock(engine.engine_lock) do
                delete!(engine.auxiliary_tasks, current_task())
            end
        end
        lock(engine.engine_lock) do
            push!(engine.auxiliary_tasks, task)
        end
        return task
    end
end

# =============================================================================
# EVENTS AND STATE
# =============================================================================

"""
Put an event on the bus. Listeners with a matching `TrigEvent` run their callbacks.

# Arguments
- `engine::Engine`: engine that owns the bus.
- `name::String`: event name.
- `data::Dict{String,Any}`: payload passed to the callbacks.
"""
fire_event!(engine::Engine, name::String, data::Dict{String,Any} = Dict{String,Any}()) =
    put!(engine.events, EngineEvent(name, data))

# =============================================================================
# LIFECYCLE
# =============================================================================

"""
Start the file watcher and process events. Blocks until `stop_engine!`; run it in a task to keep the REPL free.

# Arguments
- `engine::Engine`: engine to run.
"""
function start_engine!(engine::Engine)
    engine.running = true
    engine.file_watcher =        Threads.@spawn _watch_files(engine)
    engine.callback_watch_task = Threads.@spawn _callback_watch_loop(engine)
    engine.health_task =         Threads.@spawn _health_loop(engine)
    @info "Engine running"
    for ev in engine.events
        ev.name == "app_control" && _spawn_auxiliary!(engine, () -> _control_app!(engine, ev.data))
        listeners = lock(() -> collect(values(engine.listeners)), engine.engine_lock)
        for l in listeners
            _matches(l.trig, ev) && _dispatch(l.app, l.cb, ev.data)
        end
    end
    return nothing
end

"""
Wait for the background loops to end, stop all apps and close the event bus. The engine cannot be restarted afterwards.

# Arguments
- `engine::Engine`: engine to stop.
"""
function stop_engine!(engine::Engine)
    lock(engine.shutdown_lock) do
        engine.stopping = true
        engine.running = false
    end
    # The loops must end first so none of them restarts an app that is being stopped.
    limit = _engine_setting(engine, "engine_stop_seconds", 10)
    for task in (engine.file_watcher, engine.callback_watch_task, engine.health_task)
        task === nothing && continue
        timedwait(() -> istaskdone(task), limit) == :timed_out &&
            @warn "Engine background task did not stop within $(limit)s"
    end
    for task in lock(() -> collect(engine.auxiliary_tasks), engine.engine_lock)
        timedwait(() -> istaskdone(task), limit) == :timed_out &&
            @warn "Engine auxiliary task did not stop within $(limit)s"
    end
    for name in collect(keys(engine.apps))
        try
            stop_app!(engine, name)
        catch e
            @error "Stopping app $name failed" exception=(e, catch_backtrace())
        end
    end
    @info "Engine shutdown"
    close(engine.events)
    return nothing
end
