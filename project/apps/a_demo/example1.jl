"""Trigger and Home Assistant integration example.

Demonstrates event, state, timer, and delayed callbacks, plus a sensor lookup and publication. The app is intentionally
small: `initialize!` registers the trigger examples and each callback shows one framework interaction.

# Demonstrated callbacks
- `on_event`: consume a named engine event.
- `on_state`: react to a Home Assistant entity change.
- Timer and delay callbacks: schedule immediate and deferred work.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Demo app: event, state, timer and delay triggers with a Home Assistant sensor lookup.
using .HA_Core
import .HA_Core: app_config, initialize!

"Existing sensor that is read once after the start."
const SENSOR_ID = "sensor.athome_circuit_0_current_flow_temperature"

"""
Demo app with one trigger of each basic kind.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppExample1 <: AbstractApp
    ctx::AppContext
end

"Static configuration of the app: log file and level."
app_config(::Type{AppExample1}) = AppConfig(
    log_file="/applog/example1.log",
    log_level="INFO",
)

"Register an event, a state, a timer and a delay handler."
function initialize!(app::AppExample1)
    add_handle!(app, "ping", TrigEvent("ping"), on_ping)
    add_handle!(app, "temp", TrigState("sensor.temp"), on_temp)
    add_handle!(app, "tick", TrigEvery(1, 30), on_tick)
    add_handle!(app, "once", TrigAfter(5), on_once)
end

"Log the `ping` event."
on_ping(app, data) = @info "ping" data

"Log the old and new state of `sensor.temp`."
on_temp(app, data) = @info "temp" data["old"] data["new"]

"Log every timer tick."
on_tick(app, data) = @info "tick"

"Log the state of `SENSOR_ID` once, five seconds after the start."
function on_once(app, data)
    sensor = Hass.entity_state(Hass.client(), SENSOR_ID)
    sensor === nothing ? @warn("sensor not found", entity_id=SENSOR_ID) :
        @info("sensor state", entity_id=SENSOR_ID, state=sensor.state, attributes=sensor.attributes)
end
