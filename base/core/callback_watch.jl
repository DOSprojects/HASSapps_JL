"""
Callback supervision.

Watches the callbacks that are running right now, as opposed to the supervisor, which judges whole apps. It helps to find a callback that takes too long or a task that died without cleaning up.

Functions:
- `_track_start!`: register the current task as a running callback of an app and return its ID; `_dispatch` calls it when a callback starts.
- `_track_end!`: remove the callback again and warn when it was slow and the watchdog had not warned yet.
- `_callback_watch_loop`: the loop started by `start_engine!`. Every interval it warns once about a callback that runs longer than the limit, reports a callback task that ended without cleanup, and reports a dead file watcher.

Slow callbacks that start within `callback_startup_grace` seconds of the watchdog start are not reported, because the first run of every app compiles code.

Settings in `[engine]`: `callback_warn_seconds` (default 10), `callback_watch_interval` (default 1) and `callback_startup_grace` (default 60).
"""

"Time (`time()`) the watchdog loop started; callbacks that began within the grace period are not reported as slow."
const _WATCH_STARTED = Ref(time())

_in_startup_grace(engine::Engine, started::Real) = started - _WATCH_STARTED[] < _engine_setting(engine, "callback_startup_grace", 60)

# =============================================================================
# CALLBACK TRACKING
# =============================================================================

"""
Register the current task as a running callback of `app` and return its ID.

# Arguments
- `engine::Engine`: engine that tracks callbacks.
- `app::String`: app name.
"""
function _track_start!(engine::Engine, app::String)
    lock(engine.engine_lock) do
           id = (engine.next_id += 1)
        engine.callbacks[id] = _RunningCallback(app, time(), current_task(), false)
        return id
    end
end

"""
Remove a running callback and warn when it was slow and the watchdog did not already warn.

# Arguments
- `engine::Engine`: engine that tracks callbacks.
- `id::Int`: ID from `_track_start!`.
"""
function _track_end!(engine::Engine, id::Int)
    entry = lock(() -> pop!(engine.callbacks, id, nothing), engine.engine_lock)
        entry === nothing && return nothing
    duration = time() - entry.started
    limit = _engine_setting(engine, "callback_warn_seconds", 10)
    if !entry.warned && duration >= limit && !_in_startup_grace(engine, entry.started)
        @warn "Callback of app $(entry.app) took $(round(duration; digits=1))s (limit=$(limit)s)"
    end
    return nothing
end

# =============================================================================
# WATCHDOG LOOP
# =============================================================================

"""
Poll running callbacks and background tasks while the engine runs: warn once about a slow callback, report a
callback task that ended without cleanup, and report a dead file watcher.

# Arguments
- `engine::Engine`: engine to watch.
"""
function _callback_watch_loop(engine::Engine)
    interval = _engine_setting(engine, "callback_watch_interval", 1)
    limit = _engine_setting(engine, "callback_warn_seconds", 10)
    _WATCH_STARTED[] = time()
    while engine.running
        now = time()
            lock(engine.engine_lock) do
            for (id, entry) in collect(engine.callbacks)
                if istaskdone(entry.task)
                    delete!(engine.callbacks, id)
                    @error "Callback task of app $(entry.app) ended without cleanup"
                elseif !entry.warned && now - entry.started >= limit
                    entry.warned = true
                    _in_startup_grace(engine, entry.started) && continue
                    @warn "Callback of app $(entry.app) running for $(round(now - entry.started; digits=1))s (limit=$(limit)s)"
                end
            end
        end
        watcher = engine.file_watcher
        if watcher !== nothing && istaskfailed(watcher)
            @error "File watcher died" exception=watcher.result
            engine.file_watcher = nothing
        end
        supervisor = engine.health_task
        if supervisor !== nothing && istaskfailed(supervisor)
            @error "Supervisor died" exception=supervisor.result
            engine.health_task = nothing
        end
        sleep(interval)
    end
end
