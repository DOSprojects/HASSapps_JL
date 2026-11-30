"""
Core framework of HASSapps_JL.

Everything that is independent of a specific system lives here: the framework runs apps, delivers events to them and keeps them healthy. Integrations such as Home Assistant (`base/integrations`, `project/integrations`) plug into this core; modules (`base/modules`, `project/modules`) are shared code that the integrations and apps use.

Parts, in include order:
- `time_util` and `backoff_util`: independent helpers, included first as the nested modules `HA_Core.TimeUtil` and `HA_Core.BackoffUtil`; they are not re-exported, so callers qualify or import them. `time_util` holds the project time zone (`LocalTime`) and `backoff_util` the growing retry delays for reconnecting integrations (`Backoff`).
- `integration_registry`: startup hooks that integrations register and the bootstrap calls.
- `project_store`: project paths, configuration and secrets.
- `app_base`: app supertypes, `AppConfig`, `AppContext` and the `initialize!` / `terminate!` / `app_config` hooks.
- `app_stats`: stop types and per-app health data.
- `logging`: main log and one rotating log file per app.
- `engine`: the engine, its event bus and the start and stop of the engine.
- `callback_watch`: warnings about slow callbacks and dead tasks.
- `triggers`: trigger types, callback dispatch and handle creation.
- `handle_registry`: add and remove the trigger handles of an app.
- `lifecycle`: register, start, stop and reload apps.
- `app_reload`: `app_control` events and the watcher that reloads apps when their files change.
- `app_health`: restarts of stalled apps and the status snapshot.
- `link_status`: health of the links to other systems, reported by integrations and apps and added to the snapshot.

The public API is exported in groups below; names with a leading underscore are internal.
"""

# =============================================================================
# MODULE DEFINITION
# =============================================================================
module HA_Core

# =============================================================================
# IMPORTS
# =============================================================================
using Logging
using Dates
using InteractiveUtils: subtypes
import TOML
include("time_util.jl")
using .TimeUtil
include("backoff_util.jl")
using .BackoffUtil

# =============================================================================
# EXPORTS
# =============================================================================
export  # engine and events
        Engine,
        EngineEvent,
        start_engine!,
        stop_engine!,
        fire_event!,
        # apps
        AbstractApp,
        AppConfig,
        AppContext,
        context,
        app_config,
        app_counters,
        app_names,
        initialize!,
        terminate!,
        # app lifecycle
        register_app!,
        load_apps!,
        start_app!,
        stop_app!,
        reload_app!,
        # triggers
        AbstractTrigger,
        AbstractScheduledTrigger,
        next_fire,
        TrigEvent,
        TrigState,
        TrigEvery,
        TrigAfter,
        TrigAt,
        TrigDaily,
        TrigTask,
        add_handle!,
        delete_handle!,
        delete_all_handles!,
        iscancelled,
        cancellable_sleep,
        # app health
        StopType,
        StopOk,
        StopError,
        StopSoft,
        StopSilent,
        StopSpawn,
        CallbackStop,
        AppLockTimeout,
        stop_callback,
        heartbeat!,
        health_snapshot,
        health_command!,
        register_health_hook!,
        delete_health_hook!,
        # link health
        link_ok!,
        link_fail!,
        link_state!,
        link_reconnect!,
        link_expect!,
        link_remove!,
        link_snapshot,
        # project, secrets and integrations
        ProjectStore,
        get_secret,
        resolve_secrets,
        register_integration_startup!,
        start_integrations!,
        # logging
        app_log,
        setup_main_log!,
        log_backtrace

# =============================================================================
# INCLUDES
# =============================================================================
include("integration_registry.jl")
include("project_store.jl")
include("app_base.jl")
include("app_stats.jl")
include("logging.jl")
include("engine.jl")
include("callback_watch.jl")
include("triggers.jl")
include("handle_registry.jl")
include("lifecycle.jl")
include("app_reload.jl")
include("link_status.jl")
include("app_health.jl")

end # module HA_Core
