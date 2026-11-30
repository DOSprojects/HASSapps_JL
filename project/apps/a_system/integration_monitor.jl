"""Integration monitor app.

Reports the health of integrations that live in Home Assistant, such as RFLink or a car, in the same link health as the built-in integrations. Each link follows one Home Assistant entity (a status or availability sensor): the link is up while the entity has one of the up states and, when `expect_every` is set, was updated recently.

While Home Assistant is not connected nothing can be judged, so every link is reported `:unavailable` and no error is logged.

# Main helpers
- `_check_link`: judge one link from its entity and report it.
- `_entity_age`: seconds since the entity was last updated.
"""
# =============================================================================
# IMPORTS
# =============================================================================
using Dates
using .HA_Core
using .Hass
import .HA_Core: app_config, initialize!

"""
App that reports links to Home Assistant integrations.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppIntegrationMonitor <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level and the settings: `interval` (seconds between checks) and `links`, one
named tuple per integration with `name` (link name), `entity` (status entity), `up` (entity states that mean up) and
`expect_every` (largest age in seconds of the last update of the entity, `0` = no check). The entity of the example link is a
placeholder: replace it with the status entity of your integration.
"""
app_config(::Type{AppIntegrationMonitor}) = AppConfig(
    log_file = "/applog/integration_monitor.log",
    log_level = "INFO",
    settings = (;
        interval = 60,
        links = (
            (name = "rflink", entity = "binary_sensor.rflink_gateway", up = ("on", "online", "connected"), expect_every = 0),
        ),
    ),
)

"Register the check timer; an empty `links` setting is an error."
function initialize!(app::AppIntegrationMonitor)
    settings = context(app).config.settings
    isempty(settings.links) && error("integration_monitor: settings.links must list at least one link")
    for link in settings.links
        Hass.check_entity(link.entity)
        HA_Core.link_state!(link.name, :idle; kind = :entity)
    end
    add_handle!(app, "check", TrigEvery(5, settings.interval), on_check)
end

"""
Seconds since the entity was last updated, or `nothing` when its time is unknown.

# Arguments
- `entity`: cached entity state.
"""
function _entity_age(entity)
    isempty(entity.last_updated) && return nothing
    updated = DateTime(first(entity.last_updated, 19), dateformat"yyyy-mm-ddTHH:MM:SS")
    return Dates.value(Dates.now(Dates.UTC) - updated) / 1000
end

"""
Judge one link from its entity and report it.

# Arguments
- `client`: Home Assistant client.
- `link`: link settings.
"""
function _check_link(client, link)
    entity = Hass.entity_state(client, link.entity)
    if entity === nothing
        HA_Core.link_fail!(link.name, "entity $(link.entity) not found"; kind = :entity)
    elseif !(entity.state in link.up)
        HA_Core.link_fail!(link.name, "state is $(entity.state)"; kind = :entity)
    else
        age = link.expect_every > 0 ? _entity_age(entity) : nothing
        if age !== nothing && age > link.expect_every
            HA_Core.link_fail!(link.name, "no update for $(round(Int, age)) s"; kind = :entity)
        else
            HA_Core.link_ok!(link.name; kind = :entity)
        end
    end
    return nothing
end

"Check every link; without a Home Assistant connection all links are `:unavailable`."
function on_check(app, data)
    client = Hass.client()
    for link in context(app).config.settings.links
        if Hass.is_connected(client)
            _check_link(client, link)
        else
            HA_Core.link_state!(link.name, :unavailable; kind = :entity)
        end
    end
    return nothing
end
