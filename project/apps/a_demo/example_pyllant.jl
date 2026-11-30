"""Integration dump example.

Lists all entities of one Home Assistant integration (default `mypyllant`) and logs the state and attributes of each, once when Home Assistant
is connected. Use it to see what an integration offers before building an app on it. The platform name comes from `settings.platform`.

# Lifecycle
- `initialize!`: register a handler for the `plugin_started` event of the `Hass` integration.
- `on_hass_started`: list the entities with `list_entities`, read them with `get_sensors_attr` and log each one.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Demo app: dump of all entities of one Home Assistant integration.
using .HA_Core
import .HA_Core: app_config, initialize!

"""
Demo app that dumps all entities of one integration.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppExamplePyllant <: AbstractApp
    ctx::AppContext
end

"Static configuration of the app: log file and level, and the platform (integration) to dump."
app_config(::Type{AppExamplePyllant}) = AppConfig(
    log_file = "/applog/example_pyllant.log",
    log_level = "INFO",
    settings = (; platform = "mypyllant"),
)

"Dump once Home Assistant is connected."
function initialize!(app::AppExamplePyllant)
    add_handle!(app, "hass_started", TrigEvent("plugin_started"), on_hass_started)
end

"Log the state and attributes of every entity of the configured platform."
function on_hass_started(app, data)
    platform = context(app).config.settings.platform
    state = StepBase.PipelineState(nothing; trig = "hass_started")
    StepBase.section(state; log = true) do
        Hass.StepHass.list_entities(; platform, state)
        @info "Entities of $platform" count = length(state.data)
        Hass.StepHass.get_sensors_attr(; state)
    end
    state.stop == StepBase.OK || return nothing
    for (id, entity) in sort!(collect(state.data); by = first)
        @info "Entity" id state = entity["state"] attributes = entity["attr"]
    end
    return nothing
end
