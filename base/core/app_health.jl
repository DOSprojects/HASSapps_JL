"""
App supervision.

A background loop that checks every app on an interval, restarts apps that stalled, and publishes a status snapshot. All settings are in `[engine.supervisor]` of the project config.

What it checks:
- `heartbeat_timeout` of an app: restart when `heartbeat!` was not called in time.
- `lastrun_timeout` of an app: restart when no callback finished in time.
- A callback that hangs while holding the app lock: the restart gives up with `AppLockTimeout` after `restart_lock_timeout` seconds and tries again later.
- Restarts back off: the delay between restarts of an app starts at `restart_delay`, is multiplied by `restart_throttle` after every restart up to `restart_max`, and resets when the app is healthy. At most one app is restarted per cycle.

Settings: `scheduler_interval`, `startup_check_delay`, `log_interval`, `restart_delay`, `restart_throttle`, `restart_max`, `restart_lock_timeout`.

Functions:
- `heartbeat!`: public; an app calls it to show it is alive.
- `register_health_hook!` and `delete_health_hook!`: run `f(engine, snapshot)` after every cycle. The Hass module uses a hook to publish the status to a sensor entity.
- `health_snapshot`: status of all apps and triggers, as a dictionary.
- `health_command!`: run a text command such as `app:restart` or `app:snapshot`.
- `_health_loop`: the loop. `_check_all!`, `_check_app!`, `_restart!`, `_reset_daily!` and `_publish!` do the work of one cycle.
"""

# =============================================================================
# HOOKS
# =============================================================================

"Registered health hooks by key; every access holds `_HOOK_LOCK`."
const _HEALTH_HOOKS = Dict{String,Function}()

"Lock for every access to `_HEALTH_HOOKS`."
const _HOOK_LOCK = ReentrantLock()

"""
Run `f(engine, snapshot)` after every supervisor cycle. Registering a `key` again replaces its hook.

# Arguments
- `key::String`: name of the hook.
- `f::Function`: hook; `snapshot` is the result of [`health_snapshot`](@ref).
"""
register_health_hook!(key::String, f::Function) = lock(() -> (_HEALTH_HOOKS[key] = f; nothing), _HOOK_LOCK)

"""
Remove a health hook.

# Arguments
- `key::String`: name the hook was registered under.
"""
delete_health_hook!(key::String) = lock(() -> (delete!(_HEALTH_HOOKS, key); nothing), _HOOK_LOCK)

"Return setting `key` of `[engine.supervisor]`, or `default` when unset."
_supervisor_setting(engine::Engine, key::String, default) =
    get(_engine_setting(engine, "supervisor", Dict{String,Any}()), key, default)

# =============================================================================
# HEARTBEAT AND CHECKS
# =============================================================================

"""
Tell the supervisor that the app is alive. Needed only for apps with a `heartbeat_timeout`.

# Arguments
- `app::AbstractApp`: app that sends the heartbeat.
"""
function heartbeat!(app::AbstractApp)
    ctx = context(app)
    entry = lock(() -> get(ctx.engine.apps, ctx.name, nothing), ctx.engine.engine_lock)
    entry === nothing || lock(() -> entry.stats.ts_heartbeat = time(), entry.stats.lock)
    return nothing
end

"Seconds to wait before the next restart of the app: its current backoff, or the `restart_delay` preset."
_restart_delay(engine::Engine, m::AppStats) =
    m.delay > 0 ? m.delay : Float64(_supervisor_setting(engine, "restart_delay", 120))

"""
Request a restart when a timeout is exceeded; clear the request and the backoff once the app is healthy again.

# Arguments
- `entry::_AppEntry`: registration of the app.
- `name::String`: app name.
- `now_ts::Float64`: time of the check.
"""
function _check_app!(entry::_AppEntry, name::String, now_ts::Float64)
    m = entry.stats
    cfg = entry.config
    lock(m.lock) do
        if entry.app === nothing
            m.status == :restart_failed && (m.status = :restart_requested)
            return
        end
        m.status == :restarting && return
        reason = ""
        if cfg.heartbeat_timeout > 0 && now_ts - m.ts_heartbeat > cfg.heartbeat_timeout
            reason = "heartbeat_timeout"
        elseif cfg.lastrun_timeout > 0 && now_ts - m.ts_run > cfg.lastrun_timeout
            reason = "lastrun_timeout"
        end
        if !isempty(reason)
            m.status == :running && @warn "App $name stalled: $reason"
            m.status = :restart_requested
            m.stopinfo = reason
        else
            m.status = :running
            m.delay = 0.0
        end
    end
    return nothing
end

"""
Reload an app. A callback that never ends keeps the app lock, so the wait is limited and a failure is recorded.

# Arguments
- `engine::Engine`: engine that owns the app.
- `name::String`: app name.
- `entry::_AppEntry`: registration of the app.
"""
function _restart!(engine::Engine, name::String, entry::_AppEntry)
    lock(engine.shutdown_lock) do
        engine.stopping && return nothing
        m = entry.stats
        delay = lock(m.lock) do
            m.status = :restarting
            _restart_delay(engine, m)
        end
        try
            reload_app!(engine, name; timeout = _supervisor_setting(engine, "restart_lock_timeout", 30))
        catch e
            lock(m.lock) do
                m.status = :restart_failed
                m.stopinfo = e isa AppLockTimeout ? "lock_timeout" : "restart_failed"
            end
            @error "Restart of app $name failed" exception=_logged_exception(e, catch_backtrace())
        finally
            lock(m.lock) do
                m.ts_restart = time()
                m.restarts += 1
                m.delay = min(delay * _supervisor_setting(engine, "restart_throttle", 2), _supervisor_setting(engine, "restart_max", 7200))
            end
        end
    end
    return nothing
end

"""
Check all apps; at most one app is restarted per cycle so a slow restart cannot starve the others.

# Arguments
- `engine::Engine`: engine whose apps are checked.
"""
function _check_all!(engine::Engine)
    now_ts = time()
    entries = sort!(lock(() -> collect(engine.apps), engine.engine_lock); by = first)
    for (name, entry) in entries
        _check_app!(entry, name, now_ts)
    end
    for (name, entry) in entries
        m = entry.stats
        due = lock(m.lock) do
            m.status == :restart_requested && now_ts - m.ts_restart >= _restart_delay(engine, m)
        end
        if due && !engine.stopping
            _restart!(engine, name, entry)
            break
        end
    end
    return nothing
end

"""
At midnight, the daily figures start again from the current counters.

# Arguments
- `engine::Engine`: engine whose apps are reset.
"""
function _reset_daily!(engine::Engine)
    for entry in lock(() -> collect(values(engine.apps)), engine.engine_lock)
            m = entry.stats
        lock(() -> m.daily_base = copy(m.counters), m.lock)
    end
    return nothing
end

# =============================================================================
# SNAPSHOT AND COMMANDS
# =============================================================================

"""
Return the retry and reconnect counters of an app. The counters of an app that is stopped or whose hook fails are 0; `invokelatest`
sees the hook of a reloaded app.

# Arguments
- `app`: running app or `nothing`.
"""
function _app_counters(app)
    app === nothing && return (; retry = 0, reconn = 0)
    try
        return Base.invokelatest(app_counters, app)
    catch
        return (; retry = 0, reconn = 0)
    end
end

"""
Return the names an app shows under in the health sensor: the names of its `app_names` hook, else the name of its file, else
the app name. A stopped app or a failing hook gives the default.

# Arguments
- `entry`: registration data of the app.
- `name`: app name.
"""
function _app_names(entry, name::AbstractString)
    names = String[]
    if entry.app !== nothing
        try
            names = String.(Base.invokelatest(app_names, entry.app))
        catch
        end
    end
    isempty(names) || return names
    stem = splitext(basename(entry.file))[1]
    return [isempty(stem) ? String(name) : stem]
end

"""
Return the health of all apps.

# Arguments
- `engine::Engine`: engine whose apps are reported.

# Keywords
- `live::Bool=true`: value of the live bit, which the supervisor toggles every cycle.

# Returns
A dict with `"live"`, `"interval"` (minutes), `"apps"` (one row per app), `"triggers"` (one row per callback) and `"links"` (one row per link, see `link_snapshot`).
Rows count `run`, `ok`, `fail`, `soft`, `silent` and `spawn`; app rows also have `names` (see `app_names`), `today`, `retry` and `reconn` (see `app_counters`).
"""
function health_snapshot(engine::Engine; live::Bool = true)
    now_ts = time()
    apps = Dict{String,Any}[]
    triggers = Dict{String,Any}[]
    counts(c) = Dict{String,Any}(
        "run" => _total(c),
        "ok" => get(c, StopOk, 0),
        "fail" => get(c, StopError, 0),
        "soft" => get(c, StopSoft, 0),
        "silent" => get(c, StopSilent, 0),
        "spawn" => get(c, StopSpawn, 0),
    )
    age(ts) = ts == 0 ? -1 : round(Int, now_ts - ts)
    for (name, entry) in sort!(lock(() -> collect(engine.apps), engine.engine_lock); by = first)
        m = entry.stats
        counters = _app_counters(entry.app)
        lock(m.lock) do
            row = counts(m.counters)
            row["name"] = name
            row["names"] = _app_names(entry, name)
            row["retry"] = counters.retry
            row["reconn"] = counters.reconn
            row["status"] = string(m.status)
            row["stopinfo"] = m.stopinfo
            row["today"] = _total(m.counters) - _total(m.daily_base)
            row["restarts"] = m.restarts
            row["last_run"] = age(m.ts_run)
            row["heartbeat"] = age(m.ts_heartbeat)
            push!(apps, row)
            for (cb, per) in sort!(collect(m.callbacks); by = first)
                trow = counts(per)
                trow["app"] = name
                trow["name"] = cb
                push!(triggers, trow)
            end
        end
    end
    interval = Float64(_supervisor_setting(engine, "scheduler_interval", 60))
    return Dict{String,Any}("live" => live, "interval" => interval / 60, "apps" => apps, "triggers" => triggers, "links" => link_snapshot())
end

"""
Run a health command. Text without a colon is ignored; unknown apps and actions are logged as errors.

# Arguments
- `engine::Engine`: engine that owns the app.
- `text::AbstractString`: `"app:restart"` or `"app:snapshot"` (logs the counters of the app).
"""
function health_command!(engine::Engine, text::AbstractString)
    engine.stopping && return nothing
    parts = split(strip(text), ":"; limit = 2)
    length(parts) == 2 || return nothing
    name, action = strip.(parts)
    entry = lock(() -> get(engine.apps, String(name), nothing), engine.engine_lock)
    if entry === nothing
        @error "Health command for unknown app" app = name
    elseif action == "restart"
        _restart!(engine, String(name), entry)
    elseif action == "snapshot"
        for row in health_snapshot(engine)["apps"]
            row["name"] == name && @info "App snapshot" app = name status = row["status"] run = row["run"] ok = row["ok"] fail = row["fail"] soft = row["soft"] silent = row["silent"] spawn = row["spawn"] today = row["today"] restarts = row["restarts"]
        end
    else
        @error "Unknown health command" app = name action = action
    end
    return nothing
end

# =============================================================================
# SUPERVISOR LOOP
# =============================================================================

"""
Pass a fresh snapshot to every registered hook. A failing hook is logged and does not stop the others.

# Arguments
- `engine::Engine`: engine whose apps are reported.
- `live::Bool`: live bit for the snapshot.
"""
function _publish!(engine::Engine, live::Bool)
    snapshot = health_snapshot(engine; live)
        for (key, hook) in lock(() -> collect(_HEALTH_HOOKS), _HOOK_LOCK)
        try
            hook(engine, snapshot)
        catch e
            @error "Health hook $key failed" exception=_logged_exception(e, catch_backtrace())
        end
    end
    return nothing
end

"Touch the process heartbeat after a successful supervisor cycle."
function _touch_process_heartbeat!(engine::Engine)
    heartbeat_path = joinpath(engine.store.log_dir, "heartbeat")
    try
        touch(heartbeat_path)
    catch e
        @warn "Unable to update process heartbeat" path = heartbeat_path exception = (e, catch_backtrace())
    end
    return nothing
end

"""
Sleep in short steps so the supervisor ends soon after the engine stops.

# Arguments
- `engine::Engine`: engine whose `running` flag ends the sleep.
- `seconds::Real`: time to sleep.
"""
function _sleep_while_running(engine::Engine, seconds::Real)
    deadline = time() + seconds
    while engine.running && time() < deadline
        sleep(min(0.2, max(deadline - time(), 0.0)))
    end
end

"""
Supervisor loop of the engine: every `scheduler_interval` seconds reset the daily figures at midnight, check
the apps, publish the snapshot and, every `log_interval` cycles, log the app status.

# Arguments
- `engine::Engine`: engine to supervise.
"""
function _health_loop(engine::Engine)
    interval = Float64(_supervisor_setting(engine, "scheduler_interval", 60))
    log_interval = Int(_supervisor_setting(engine, "log_interval", 10))
    logs = get(engine.store.config, "logs", Dict{String,Any}())
    log_size, log_generations = _log_rotation(engine.store)
    status_logger = _FileLogger(
        _log_path(engine.store, get(logs, "log_health", get(logs, "log_heath", "health.log"))),
        Info;
        source = "HA_Core",
        max_size = log_size,
        generations = log_generations,
    )
    _sleep_while_running(engine, _supervisor_setting(engine, "startup_check_delay", 10))
    live = false
    day = Date(now())
    cycle = max(log_interval - 1, 0)
    try
        while engine.running
            try
                if Date(now()) != day
                    day = Date(now())
                    _reset_daily!(engine)
                end
                _check_all!(engine)
                live = !live
                _publish!(engine, live)
                _touch_process_heartbeat!(engine)
                cycle += 1
                if log_interval > 0 && cycle % log_interval == 0
                    with_logger(status_logger) do
                        snapshot = health_snapshot(engine)
                        for row in snapshot["apps"]
                            @info "App status" app = row["name"] status = row["status"] run = row["run"] ok = row["ok"] fail = row["fail"] restarts = row["restarts"]
                        end
                        for row in snapshot["links"]
                            @info "Link status" link = row["name"] state = row["state"] since = row["since"] last_ok = row["last_ok"] ok = row["n_ok"] fail = row["n_fail"] reconn = row["n_reconnect"] error = row["last_error"]
                        end
                    end
                end
            catch e
                @error "Supervisor cycle failed" exception=_logged_exception(e, catch_backtrace())
            end
            _sleep_while_running(engine, interval)
        end
    finally
        close(status_logger)
    end
    return nothing
end
