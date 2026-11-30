"""Home Assistant simulation example.

Uses `HassSim` instead of a network connection, registers a timer and event callback, and drives a simulated sensor.
Useful for exercising app lifecycle and trigger behavior without a running Home Assistant instance.

# Lifecycle
- `initialize!`: register the simulated sensor and timer.
- `on_tick`: update the simulated state and fire the demonstration event.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Demo app: drives the in-memory `HassSim` sensor with a timer and fires `ping` events.
using .HA_Core
using .HassSim
import .HA_Core: app_config, initialize!

"""
Demo app that simulates a sensor without a Home Assistant connection.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppExample2 <: AbstractApp
    ctx::AppContext
end

"Static configuration of the app: log file and level."
app_config(::Type{AppExample2}) = AppConfig(
    log_file="/applog/example2.log",
    log_level="INFO",
)

"Create the simulated sensor that fires `state_changed` events and register the timer."
function initialize!(app::AppExample2)
    ctx = context(app)
    ctx.state[:hass] = LibHassSim(
        Dict("sensor.temp" => :sensor);
        on_change=(entity, old, new, attrs) -> fire_event!(
            ctx.engine,
            "state_changed",
            Dict{String, Any}("entity" => entity, "old" => old, "new" => new, "attrs" => attrs),
        ),
    )
    add_handle!(app, "sensor", TrigEvery(3, 3), on_sensor)
end

"Randomize the simulated sensor and fire the `ping` event with its state."
function on_sensor(app, data)
    ctx = context(app)
    hass = ctx.state[:hass]
    randomize!(hass)
    fire_event!(ctx.engine, "ping", Dict{String, Any}("state" => get_state(hass, "sensor.temp")))
end
