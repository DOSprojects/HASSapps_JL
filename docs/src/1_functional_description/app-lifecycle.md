# App lifecycle

An app is a Julia type extending `AbstractApp`. 
The framework owns its lifecycle; app code only supplies configuration, initialization, callbacks, and optional resource cleanup.

## App definition

```julia
using .HA_Core
import .HA_Core: app_config, initialize!

mutable struct Example <: AbstractApp
    ctx::AppContext
end

app_config(::Type{Example}) = AppConfig(
    log_file = "/applog/example.log",
    log_level = "INFO",
)

function initialize!(app::Example)
    add_handle!(app, "tick", TrigEvery(1, 30), on_tick)
end

on_tick(app, data) = @info "tick"
```

The default constructor receives an `AppContext`. The context provides:

- `context(app).engine`: event engine that owns the app.
- `context(app).store`: project paths and resolved configuration.
- `context(app).state`: app-owned mutable state.
- `context(app).handles`: registered trigger handles.
- `context(app).lock`: prevents callbacks of one app from overlapping.

## Start

The registry discovers new `AbstractApp` subtypes while including files. For every discovered type it:

1. Reads `app_config`.
2. Creates an `AppEntry`.
3. Creates an `AppContext` and app instance.
4. Opens the app log file.
5. Logs `App startup` to that app log.
6. Calls `initialize!(app)`.
7. Starts all handles registered by `initialize!`.
8. Logs the app as started to the main engine log.

`initialize!` should register handles and initialize resources. It should not contain framework startup or shutdown logging; the framework supplies those entries.

## Callback execution

A matching trigger dispatches its callback in a task. The callback runs under the app logger and app lock. Callbacks of one app do not overlap. If callbacks arrive faster than they finish, pending callbacks are limited by the engine queue setting.

An app callback receives:

```julia
callback(app, data)
```

`data` is an empty dictionary for timers and contains event-specific values for event and state triggers.

## Stop and reload

Stopping an app:

1. Marks its context inactive.
2. Calls the optional `terminate!(app)` hook.
3. Cancels all registered handles.
4. Logs `App shutdown` to the app log.
5. Closes the app logger.

The default `terminate!(::AbstractApp) = nothing` is sufficient when an app owns no external resources. Define `terminate!` only to close resources or perform app-specific cleanup.

Reload follows the same stop sequence, then creates a fresh app instance and runs `initialize!` again.

## Hot reload

While the engine runs, a change to an app file is applied without a restart. It works in two steps:

1. **Load with Revise.** Every app file listed in `apps.toml` is loaded with `Revise.includet`, so Revise tracks it. After a change, `Revise.revise()` replaces the method definitions in place: new and changed functions, including your callbacks, take effect at once.
2. **Watcher and reload.** A watcher task checks the modification time of every app file every `file_watch_interval` seconds (`[engine]` in `project.toml`, default 10). When a file changed, the watcher calls `Revise.revise()` once and then reloads the apps of that file: the app is stopped as described above (`terminate!`, handles cancelled, log closed), `app_config` is read again, and a new app instance runs `initialize!` and registers its handles again. A changed trigger, interval, setting or `AppConfig` therefore takes effect too.

What this means in practice:

- **Only the changed app restarts.** Other apps and the integrations keep running.
- **The running state of the app is lost.** The new instance has a new `AppContext`, so `context(app).state` starts empty. Keep values that must survive a reload in Home Assistant or in a file, not in the app.
- **A failure keeps the old behaviour.** When the new file does not load, or `initialize!` throws, the error is logged and the watcher tries again at the next change of that file. When `app_config` throws, the running app is left as it is.
- **`apps.toml` is watched too.** An app added to the list starts at once. An app removed from the list is stopped and removed.
- **What needs a restart of the process.** Changes to a `struct` definition, a module (`[modules]`), an integration, `project.toml` or `secrets.toml`. Revise cannot redefine a type, and these files are loaded only at startup.

To reload an app by hand, publish an `app_control` event with `"action" => "reload"` and `"app" => name` (the actions are `start`, `stop` and `reload`).
