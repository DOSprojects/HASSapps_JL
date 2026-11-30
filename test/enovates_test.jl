using Test
isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core
if !isdefined(Main, :StepBase)
    for file in ("step_base.jl", "step_conversion.jl", "step_tolerance.jl", "step_regex.jl", "step_buffer.jl")
        include(joinpath(@__DIR__, "..", "base", "modules", "steps", file))
    end
end
using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

isdefined(Main, :Modbus) || include(joinpath(@__DIR__, "..", "base", "integrations", "modbus", "modbus.jl"))
isdefined(Main, :Hass) || include(joinpath(@__DIR__, "hass_stub.jl"))
include(joinpath(@__DIR__, "modbus_fake.jl"))

struct EnFakeApp <: AbstractApp
    ctx::Any
end

include(joinpath(@__DIR__, "..", "project", "apps", "a_modbus", "enovates.jl"))

@testset "enovates" begin
    port = 18503
    regs = Dict{Int,UInt16}(
        0 => 0x0003, 1 => 0x0019,                                           # version 3.25
        52 => 1, 53 => 2, 54 => 3, 55 => 4, 56 => 5,
        200 => 0x0010, 203 => 230, 206 => 3700,                             # current, voltage, power
        209 => 0x0001, 210 => 0x86a0,                                       # wallbox current 100.0
        215 => 0x0001, 216 => 0x86a0,                                       # energy 100.0
        300 => 7, 400 => 16000,
    )
    behavior = Ref(:ok)
    writes = Any[]
    server, server_task = fake_modbus(port; regs, behavior, writes)
    conn = Modbus.Connection("127.0.0.1", port; timeout = 0.5, retries = 0, retry = 0.2)
    app = EnFakeApp((; config = app_config(AppEnovates), store = (; config = Dict(), local_time = HA_Core.TimeUtil.LocalTime("Europe/Brussels")), state = Dict{Symbol,Any}(:modbus => conn)))
    reset() = (empty!(Hass.SENSORS); empty!(Hass.ATTRIBUTES))
    try
        @testset "polls" begin
            reset()
            S = Hass.SENSORS
            on_version(app, Dict{String,Any}())
            @test S["sensor.enovates_version"] == 3.25
            on_state(app, Dict{String,Any}())
            @test [S["sensor.enovates_$e"] for e in ("occp_state", "load_shedding", "load_state", "cont_state", "led_idx")] == [1, 2, 3, 4, 5]
            on_power(app, Dict{String,Any}())
            @test S["sensor.enovates_current"] == 0.016 && S["sensor.enovates_voltage"] == 230
            @test S["sensor.enovates_power"] == 3.7
            @test S["sensor.enovates_wallbox_current"] == 100.0 && S["sensor.enovates_e_total"] == 100.0
            on_mode3(app, Dict{String,Any}())
            @test S["sensor.enovates_mode3_state"] == 7
            on_current_set(app, Dict{String,Any}())
            @test S["sensor.enovates_current_set"] == 16.0 && S["sensor.enovates_power_set"] == 3.68
        end

        @testset "commands" begin
            reset()
            on_command(app, Dict{String,Any}("entity" => app_config(AppEnovates).commands.command_entity, "new" => "set_c_cur:10.5"))
            @test regs[400] == 10500 && Hass.SENSORS["sensor.enovates_current_set"] == 10.5
            on_command(app, Dict{String,Any}("new" => "set_c_pwr:3.7"))
            @test regs[400] == 16086 && writes[end] == (400, UInt16[16086])          # 3.7 kW at 230 V, rounded down
            n = length(writes)
            @test_logs (:error, r"value is no number") on_command(app, Dict{String,Any}("new" => "set_c_cur:abc"))
            @test_logs (:error, r"out of range") on_command(app, Dict{String,Any}("new" => "set_c_cur:70"))
            on_command(app, Dict{String,Any}("new" => "other:5"))
            on_command(app, Dict{String,Any}("new" => "no colon"))
            on_command(app, Dict{String,Any}("new" => nothing))
            @test length(writes) == n
        end

        @testset "failures" begin
            reset()
            behavior[] = :exception
            @test_logs (:error, r"^enovates_mode3: Modbus poll failed") on_mode3(app, Dict{String,Any}())
            @test !haskey(Hass.SENSORS, "sensor.enovates_mode3_state")
            @test Modbus.counters(conn) == (; retry = 1, reconn = 1) && conn.sock === nothing
            behavior[] = :ok
            sleep(0.3)
            on_mode3(app, Dict{String,Any}())
            @test Hass.SENSORS["sensor.enovates_mode3_state"] == 7
            # reading past the end of the answer stops the section with an error
            short = StepBase.PipelineState(nothing; trig = "short")
            @test_logs (:error, r"^short: Unable to read uint32") StepBase.section(short; log = true) do
                Modbus.StepModbus.read_buffer(; conn, fc = 3, first = 400, last = 400, state = short)
                StepBuffer.read_uint32(; state = short)
            end
        end

        @testset "close" begin
            Modbus.close!(conn)
            @test conn.sock === nothing
        end
    finally
        close(server)
        istaskdone(server_task) || schedule(server_task, InterruptException(); error = true)
    end
end
