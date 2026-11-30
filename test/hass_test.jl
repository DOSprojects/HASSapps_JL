"""Integration test for the real Home Assistant instance."""

using Dates
using Random
using Test
using TOML

include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core
if !isdefined(Main, :StepBase)
	for file in ("step_base.jl", "step_conversion.jl", "step_tolerance.jl", "step_regex.jl", "step_buffer.jl")
		include(joinpath(@__DIR__, "..", "base", "modules", "steps", file))
	end
end
include(joinpath(@__DIR__, "..", "base", "integrations", "hass", "hass.jl"))

const PROJECT_ROOT = normpath(joinpath(@__DIR__, ".."))
const CONFIG_PATH = joinpath(PROJECT_ROOT, "project", "_config", "project.toml")
const SECRETS_PATH = joinpath(PROJECT_ROOT, "project", "_config", "secrets.toml")
const REAL_SENSOR = "sensor.athome_circuit_0_current_flow_temperature"
const TEST_SENSOR = "sensor.jl_sensor"
const TEST_BINARY_SENSOR = "binary_sensor.jl_binary_sensor"
const TEST_TEXT = "input_text.jl_text"
const TEST_NUMBER = "input_number.jl_number"
const TEST_TIME = "input_datetime.jl_time"

function wait_until(predicate; timeout::Real=15)
	deadline = time() + timeout
	while time() < deadline
		predicate() && return true
		sleep(0.1)
	end
	return false
end

config = TOML.parsefile(CONFIG_PATH)
secrets = TOML.parsefile(SECRETS_PATH)
store = ProjectStore(PROJECT_ROOT, config, secrets)
engine = Engine()
engine_task = Threads.@spawn start_engine!(engine)
hass_config = store.config["integrations"]["hass"]
url = string(rstrip(String(hass_config["url"]), '/'), ":", hass_config["port"])
client = Hass.start!(engine; url=url, token=String(hass_config["token"]))

try
	@testset "Real Home Assistant" begin
		@test wait_until(() -> Hass.is_connected(client))

		@testset "Read real sensor" begin
			sensor = Hass.entity_state(client, REAL_SENSOR)
			@test sensor !== nothing
			sensor === nothing || @info(
				"real Home Assistant sensor",
				entity_id=REAL_SENSOR,
				state=sensor.state,
				attributes=sensor.attributes,
			)
		end

		@testset "Read and write test entities" begin
			@testset TEST_SENSOR begin
				@test Hass.entity_exists(client, TEST_SENSOR; remote=true)
				@test Hass.entity_state(client, TEST_SENSOR) !== nothing
				new_state = string(round(rand() * 100; digits=2))
				Hass.set_state(client, TEST_SENSOR, new_state; attributes=Dict("source" => "has_test"))
				@test wait_until(() -> Hass.entity_state(client, TEST_SENSOR).state == new_state)
			end

			@testset TEST_BINARY_SENSOR begin
				@test Hass.entity_exists(client, TEST_BINARY_SENSOR; remote=true)
				@test Hass.entity_state(client, TEST_BINARY_SENSOR) !== nothing
				new_state = rand(Bool) ? "on" : "off"
				Hass.set_state(client, TEST_BINARY_SENSOR, new_state)
				@test wait_until(() -> Hass.entity_state(client, TEST_BINARY_SENSOR).state == new_state)
			end

			@testset TEST_TEXT begin
				@test Hass.entity_exists(client, TEST_TEXT; remote=true)
				@test Hass.entity_state(client, TEST_TEXT) !== nothing
				new_state = "jl-$(rand(1000:9999))"
				Hass.services(client).input_text.set_value(entity_id=TEST_TEXT, value=new_state)
				@test wait_until(() -> Hass.entity_state(client, TEST_TEXT).state == new_state)
			end

			@testset TEST_NUMBER begin
				@test Hass.entity_exists(client, TEST_NUMBER; remote=true)
				@test Hass.entity_state(client, TEST_NUMBER) !== nothing
				new_state = round(rand() * 100; digits=1)
				Hass.services(client).input_number.set_value(entity_id=TEST_NUMBER, value=new_state)
				@test wait_until(() -> Hass.entity_state(client, TEST_NUMBER).state == string(new_state))
			end

			@testset TEST_TIME begin
				@test Hass.entity_exists(client, TEST_TIME; remote=true)
				@test Hass.entity_state(client, TEST_TIME) !== nothing
				new_state = Dates.format(DateTime(now(UTC)) + Minute(rand(0:59)), "yyyy-mm-dd HH:MM:SS")
				Hass.services(client).input_datetime.set_datetime(entity_id=TEST_TIME, datetime=new_state)
				@test wait_until(() -> Hass.entity_state(client, TEST_TIME).state == new_state)
			end
		end
	end
finally
	Hass.stop!(client)
	stop_engine!(engine)
	wait(engine_task)
end
