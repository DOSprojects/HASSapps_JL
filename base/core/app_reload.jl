"""
App control and file watching.

Two ways an app is started, stopped or reloaded from outside the app itself, built on the functions of `lifecycle.jl`.

Parts:
- `_control_app!`: handles `app_control` events, so a `start`, `stop` or `reload` can be requested through the event bus. Failures are logged and never stop the engine.
- `_watch_files`: polls the app files once per interval and reloads changed apps. `Revise.revise()` runs once per poll when files changed, and a failed reload keeps the old `mtime` so the next poll retries.
"""

# =============================================================================
# CONSTANTS
# =============================================================================

"App files that failed to load, with the `mtime` of the failed attempt; the watcher retries them."
const _FAILED_APP_FILES = Dict{String,Float64}()

# =============================================================================
# CONTROL
# =============================================================================

"""
Run an `app_control` event: `data` holds `"action"` (`"start"`, `"stop"` or `"reload"`) and `"app"` (app name).
Failures are logged, so a bad request cannot stop the engine.
"""
function _control_app!(engine::Engine, data::Dict{String,Any})
    lock(engine.shutdown_lock) do
        engine.stopping && return nothing
        action = get(data, "action", nothing)
        name = get(data, "app", nothing)
        try
            haskey(engine.apps, name) || error("Unknown app '$name'")
            if action == "start"
                start_app!(engine, name)
            elseif action == "stop"
                stop_app!(engine, name)
            elseif action == "reload"
                reload_app!(engine, name)
            else
                error("Unknown action '$action'")
            end
        catch e
            @error "app_control failed" action app=name exception=(e, catch_backtrace())
        end
    end
    return nothing
end

# =============================================================================
# FILE WATCHING
# =============================================================================

"""
Load again the app files that failed to load and changed since.

# Arguments
- `engine::Engine`: engine that owns the apps.
"""
function _retry_failed_apps!(engine::Engine)
    for (path, previous_mtime) in collect(_FAILED_APP_FILES)
        current_mtime = isfile(path) ? mtime(path) : previous_mtime
        current_mtime == previous_mtime && continue
        relative = relpath(path, engine.store.app_dir)
        load_apps!(engine, engine.store.app_dir; files = [relative])
        has_app = any(normpath(entry.file) == normpath(path) for entry in values(engine.apps))
        has_app && delete!(_FAILED_APP_FILES, path)
    end
    return nothing
end

"Return the path of `apps.toml` in the project configuration folder."
function _apps_config_path(engine::Engine)
    return joinpath(engine.store.project_root, "project", "_config", "apps.toml")
end

"""
Start the apps that were added to `apps.toml` and stop the ones that were removed from it.

# Arguments
- `engine::Engine`: engine that owns the apps.
- `path::String`: path of `apps.toml`.
"""
function _load_new_apps!(engine::Engine, path::String)
    config = TOML.parsefile(path)
    files = get(config, "apps", nothing)
    files isa AbstractVector || error("Missing required configuration: apps = [...] in $path")
    existing = Set(normpath(entry.file) for entry in values(engine.apps) if !isempty(entry.file))
    additions = String[]
    for file in files
        candidate = normpath(joinpath(engine.store.app_dir, String(file)))
        candidate in existing || push!(additions, String(file))
    end
    isempty(additions) || load_apps!(engine, engine.store.app_dir; files = additions)
    configured = Set(normpath(joinpath(engine.store.app_dir, String(file))) for file in files)
    removed = setdiff(existing, configured)
    for path_to_remove in removed
        name = nothing
        for (candidate, entry) in engine.apps
            normpath(entry.file) == path_to_remove && (name = candidate; break)
        end
        name === nothing && continue
        try
            stop_app!(engine, name; timeout = _supervisor_setting(engine, "restart_lock_timeout", 30))
            lock(engine.engine_lock) do
                delete!(engine.apps, name)
            end
            @info "App stopped after removal from apps.toml" app = name
        catch error
            @error "Removed app could not be stopped; keeping it registered" app = name exception = (error, catch_backtrace())
        end
    end
    return nothing
end

"""
    _watch_files(engine)

Poll app files while the engine runs. On a change, let Revise update the methods and reload that app.
The poll period is `[engine].file_watch_interval` in seconds (default 10).
"""
function _watch_files(engine::Engine)
    interval = _engine_setting(engine, "file_watch_interval", 10.0)
    apps_path = _apps_config_path(engine)
    apps_mtime = isfile(apps_path) ? mtime(apps_path) : 0.0
    while engine.running
        current_apps_mtime = isfile(apps_path) ? mtime(apps_path) : apps_mtime
        if current_apps_mtime != apps_mtime
            try
                _load_new_apps!(engine, apps_path)
                apps_mtime = current_apps_mtime
            catch e
                @error "Reload of apps.toml failed" exception = (e, catch_backtrace())
            end
        end
        _retry_failed_apps!(engine)
        changes = Tuple{String,_AppEntry,Float64}[]
            for (name, entry) in lock(() -> collect(engine.apps), engine.engine_lock)
            isempty(entry.file) && continue
            mt = isfile(entry.file) ? mtime(entry.file) : entry.mtime
            mt == entry.mtime && continue
            push!(changes, (name, entry, mt))
        end
        isempty(changes) || Main.Revise.revise()
        for (name, entry, mt) in changes
            engine.running || break
            try
                reload_app!(engine, name)
                entry.mtime = mt
            catch e
                @error "Reload of app $name failed" exception=(e, catch_backtrace())
            end
        end
        sleep(interval)
    end
end
