"""Home Assistant entity and trigger example.

Reads and writes representative Home Assistant entities, demonstrates state and event triggers, and publishes test values
through the `Hass` module. Helper entity IDs are constants so the example remains easy to adapt or disable.

# Lifecycle
- `initialize!`: register entity-state and timer callbacks.
- `on_state` and timer callbacks: demonstrate reads, writes, and service calls.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Demo app: reads and writes Home Assistant entities through the `Hass` module.
#
# Needs the helper entities `TEST_*` to exist in Home Assistant.
using Dates
using Random
using .HA_Core
import .HA_Core: app_config, initialize!

"Existing sensor that is read and watched."
const REAL_SENSOR = "sensor.electricity_maps_elektriciteitsnet_percentage_fossiele_brandstoffen"

"Helper sensor that gets random values."
const TEST_SENSOR = "sensor.jl_sensor"

"Helper binary sensor that gets random values."
const TEST_BINARY_SENSOR = "binary_sensor.jl_binary_sensor"

"Helper input text that gets random text."
const TEST_TEXT = "input_text.jl_text"

"Helper input number that gets random values."
const TEST_NUMBER = "input_number.jl_number"

"Helper input datetime that gets the current time."
const TEST_TIME = "input_datetime.jl_time"

"""
Demo app that exercises the Hass API.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppExampleHass <: AbstractApp
    ctx::AppContext
end

"Static configuration of the app: log file and level."
app_config(::Type{AppExampleHass}) = AppConfig(
    log_file="/applog/example_hass.log",
    log_level="INFO",
)

"Register a timer or state handler per entity of the example."
function initialize!(app::AppExampleHass)
    add_handle!(app, "realsensor", TrigEvery(1, 60), on_realsensor)
    add_handle!(app, "realsensor_change", TrigState(REAL_SENSOR), on_realsensor_change)
    add_handle!(app, "testsensor", TrigEvery(2, 360), on_testsensor)
    add_handle!(app, "testbinary", TrigEvery(2, 360), on_testbinary)
    add_handle!(app, "testtext", TrigEvery(2, 360), on_testtext)
    add_handle!(app, "testnumber", TrigEvery(2, 360), on_testnumber)
    add_handle!(app, "testtime", TrigEvery(2, 360), on_testtime)
end

"""
Read the state of an entity; a missing entity is logged as warning.

# Arguments
- `client`: Home Assistant client.
- `entity_id`: entity ID.

# Returns
The state, or `nothing` when the entity does not exist.
"""
function read_state(client, entity_id)
    state = Hass.entity_state(client, entity_id)
    state === nothing && @warn("HASS entity not found", entity_id=entity_id)
    return state
end

"Log the state of `REAL_SENSOR`."
function on_realsensor(app, data)
    client = Hass.client()
    state = read_state(client, REAL_SENSOR)
    state === nothing || @info("HASS entity state", entity_id=REAL_SENSOR, state=state.state, attributes=state.attributes)
end

"Log a change of `REAL_SENSOR`."
function on_realsensor_change(app, data)
    @info(
        "HASS entity changed",
        entity_id = data["entity"],
        old = data["old"],
        new = data["new"],
    )
end

"Write a random value to `TEST_SENSOR` and log the state."
function on_testsensor(app, data)
    client = Hass.client()
    sensor_value = string(round(rand() * 100; digits=2))
    state = StepBase.PipelineState(Dict("state" => sensor_value, "attr" => Dict("source" => "example_hass")); trig = "testsensor")
    StepBase.section(state; log = true) do
        Hass.StepHass.set_sensor_attr(; id = TEST_SENSOR, state)
    end
    entity = read_state(client, TEST_SENSOR)
    entity === nothing || @info("HASS entity state", entity_id=TEST_SENSOR, state=entity.state, attributes=entity.attributes)
end

"Write a random `on` or `off` to `TEST_BINARY_SENSOR` and log the state."
function on_testbinary(app, data)
    client = Hass.client()
    state = StepBase.PipelineState(rand(Bool); trig = "testbinary")
    StepBase.section(state; log = true) do
        Hass.StepHass.set_binary_sensor(; id = TEST_BINARY_SENSOR, state)
    end
    entity = read_state(client, TEST_BINARY_SENSOR)
    entity === nothing || @info("HASS entity state", entity_id=TEST_BINARY_SENSOR, state=entity.state, attributes=entity.attributes)
end

"Set a random text on `TEST_TEXT` through a service call and log the state."
function on_testtext(app, data)
    client = Hass.client()
    run = StepBase.PipelineState(nothing; trig = "testtext")
    StepBase.section(run; log = true) do
        Hass.StepHass.run_service(; service = "input_text/set_value", state = run, entity_id = TEST_TEXT, service_data = Dict("value" => "jl-$(rand(1000:9999))"))
    end
    state = read_state(client, TEST_TEXT)
    state === nothing || @info("HASS entity state", entity_id=TEST_TEXT, state=state.state, attributes=state.attributes)
end

"Set a random value on `TEST_NUMBER` through a service call and log the state."
function on_testnumber(app, data)
    client = Hass.client()
    run = StepBase.PipelineState(nothing; trig = "testnumber")
    StepBase.section(run; log = true) do
        Hass.StepHass.run_service(; service = "input_number/set_value", state = run, entity_id = TEST_NUMBER, service_data = Dict("value" => round(rand() * 100; digits=1)))
    end
    state = read_state(client, TEST_NUMBER)
    state === nothing || @info("HASS entity state", entity_id=TEST_NUMBER, state=state.state, attributes=state.attributes)
end

"Set the current time on `TEST_TIME` through a service call and log the state."
function on_testtime(app, data)
    client = Hass.client()
    run = StepBase.PipelineState(nothing; trig = "testtime")
    StepBase.section(run; log = true) do
        Hass.StepHass.run_service(; service = "input_datetime/set_datetime", state = run, entity_id = TEST_TIME, service_data = Dict("datetime" => Dates.format(now(), "yyyy-mm-dd HH:MM:SS")))
    end
    state = read_state(client, TEST_TIME)
    state === nothing || @info("HASS entity state", entity_id=TEST_TIME, state=state.state, attributes=state.attributes)
end
