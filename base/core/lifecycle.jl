"""
App lifecycle.

Controls the life of every app from registration to shutdown. Control events and file watching are in `app_reload.jl`.

Registration:
- `register_app!`: add an app under a name and start it; with `file` set it is hot-reloaded when that file changes.
- `load_apps!`: include the configured app files (tracked by Revise) and register each new `AbstractApp` subtype. A missing file or a file without a new app is an error.

Start, stop and reload:
- `start_app!`: create a fresh app instance and context, run `initialize!` under the app logger, and clean up the handles when it throws.
- `stop_app!`: run `terminate!`, cancel all handles and close the app logger. It waits for a running callback; an optional `timeout` throws `AppLockTimeout` and leaves the app running.
- `reload_app!`: stop and start an app, used for file changes and restarts by the supervisor.
"""

# =============================================================================
# REGISTRATION
# =============================================================================

"""
Add an app under `name` and start it. With `file` set, the app reloads when that file changes.

# Arguments
- `engine::Engine`: engine that owns the app.
- `name::String`: unique app name.
- `type::Type{<:AbstractApp}`: app type, constructed with an `AppContext`.

# Keywords
- `file::String=""`: source file to watch for hot reload; empty disables it.
"""
function register_app!(engine::Engine, name::String, type::Type{<:AbstractApp}; file::String = "")
    lock(engine.engine_lock) do
        haskey(engine.apps, name) && error("App '$name' already registered")
        config = Base.invokelatest(app_config, type)
        engine.apps[name] =
            _AppEntry(type, config, file, isfile(file) ? mtime(file) : 0.0, nothing, nothing, AppStats())
    end
    try
        start_app!(engine, name)
    catch
        lock(engine.engine_lock) do
            delete!(engine.apps, name)
        end
        rethrow()
    end
end

"""
Include configured `.jl` files under `dir` (tracked by Revise) and register each new `AbstractApp` subtype
under its type name, watching the file it came from. Missing or invalid configured files stop startup.

# Arguments
- `engine::Engine`: engine that owns the apps.
- `dir::String`: base folder for configured app files.

# Keywords
- `mod::Module=Main`: module the files are included into.
- `files::AbstractVector`: Julia files relative to `dir`.
"""
function load_apps!(engine::Engine, dir::String; mod::Module = Main, files::AbstractVector)
    for file in files
        path = isabspath(String(file)) ? String(file) : joinpath(dir, String(file))
        try
            isfile(path) || error("Configured app file does not exist: $path")
            before = Set(Base.invokelatest(subtypes, AbstractApp))
            Main.Revise.includet(mod, path)
            loaded = false
            for T in Base.invokelatest(subtypes, AbstractApp)
                T in before && continue
                loaded = true
                register_app!(engine, string(nameof(T)), T; file = path)
            end
            if !loaded
                stem = splitext(basename(path))[1]
                candidate = "App" * join(uppercasefirst.(split(stem, '_')))
                if haskey(engine.apps, candidate)
                    loaded = true
                end
                for T in Base.invokelatest(subtypes, AbstractApp)
                    string(nameof(T)) == candidate || continue
                    haskey(engine.apps, candidate) && continue
                    loaded = true
                    register_app!(engine, candidate, T; file = path)
                end
                if !loaded && !haskey(engine.apps, candidate)
                    Base.include(mod, path)
                    for T in Base.invokelatest(subtypes, AbstractApp)
                        string(nameof(T)) == candidate || continue
                        loaded = true
                        register_app!(engine, candidate, T; file = path)
                    end
                end
            end
            loaded || error("Configured app file defines no new AbstractApp: $path")
        catch e
            isfile(path) && (_FAILED_APP_FILES[path] = mtime(path))
            @error "Load of app file failed; other apps continue" app_file = path exception = (e, catch_backtrace())
        end
    end
end

# =============================================================================
# START, STOP AND RELOAD
# =============================================================================

"""
Create a fresh app instance and run its `initialize!`. Handles are cleaned up if it throws.

# Arguments
- `engine::Engine`: engine that owns the app.
- `name::String`: registered app name.

# Returns
The new app instance.
"""
function start_app!(engine::Engine, name::String)
    entry = engine.apps[name]
    entry.app === nothing || error("App '$name' already running")
    ctx = AppContext(name, engine, entry.config, engine.store)
    app = Base.invokelatest(entry.type, ctx)
    entry.ctx = ctx
    entry.app = app
        lock(ctx.app_lock) do
        try
            _with_app_logger(ctx) do
                @info "App startup"
                Base.invokelatest(initialize!, app)
            end
        catch
            ctx.active = false
            try
                delete_all_handles!(app)
            catch
            end
            _close_app_logger!(ctx)
            entry.app = nothing
            rethrow()
        end
    end
    @info "App '$name' started"
    m = entry.stats
    lock(m.lock) do
        m.status = :running
        m.ts_heartbeat = m.ts_run = time()
    end
    return app
end

"""
Run `terminate!`, then cancel all handles of the app. Waits for a running callback to finish.

# Arguments
- `engine::Engine`: engine that owns the app.
- `name::String`: registered app name.

# Keywords
- `timeout=nothing`: seconds to wait for a running callback; an `AppLockTimeout` is thrown and the app keeps running.
"""
function stop_app!(engine::Engine, name::String; timeout::Union{Real,Nothing} = nothing)
    entry = engine.apps[name]
    app = entry.app
    app === nothing && return nothing
    ctx = entry.ctx
    _lock_within(ctx.app_lock, timeout, name) do
        ctx.active = false
        try
            _with_app_logger(ctx) do
                Base.invokelatest(terminate!, app)
            end
        finally
            try
                delete_all_handles!(app)
            finally
                _with_app_logger(ctx) do
                    @info "App shutdown"
                end
                _close_app_logger!(ctx)
            end
        end
    end
    entry.app = nothing
    lock(entry.stats.lock) do
            entry.stats.status == :restarting || (entry.stats.status = :stopped)
    end
    @info "App '$name' stopped"
    return nothing
end

"""
Stop the app, then start it again with a new instance. The `AppConfig` is read again first, so a changed `app_config`
takes effect; when it throws, the app keeps running.

# Arguments
- `engine::Engine`: engine that owns the app.
- `name::String`: registered app name.

# Keywords
- `timeout=nothing`: seconds to wait for a running callback, see [`stop_app!`](@ref).
"""
function reload_app!(engine::Engine, name::String; timeout::Union{Real,Nothing} = nothing)
    entry = engine.apps[name]
    config = Base.invokelatest(app_config, entry.type)
    stop_app!(engine, name; timeout)
    entry.config = config
    start_app!(engine, name)
end
