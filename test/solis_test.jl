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

struct SolisFakeApp <: AbstractApp
    ctx::Any
end

include(joinpath(@__DIR__, "..", "project", "apps", "a_modbus", "solis.jl"))

@testset "Solis" begin
    port = 18504
    regs = Dict{Int,UInt16}(
        33251 => 2300, 33252 => 100, 33257 => 0, 33258 => 2000,
        33263 => 0, 33264 => 2000, 33275 => 0,
        43110 => 0x0021, 43141 => 10,
    )
    behavior = Ref(:ok)
    writes = Any[]
    server, server_task = fake_modbus(port; regs, behavior, writes)
    conn = Modbus.Connection("127.0.0.1", port; timeout = 0.5, retries = 0, retry = 0.1)
    app = SolisFakeApp((; config = app_config(AppSolis), store = (; config = Dict(), local_time = HA_Core.TimeUtil.LocalTime("Europe/Brussels")), state = Dict{Symbol,Any}(:modbus => conn)))
    try
        empty!(Hass.SENSORS)
        on_solis_grid(app, nothing)
        @test Hass.SENSORS["sensor.solis_grid_voltage"] == 230.0
        @test Hass.SENSORS["sensor.solis_grid_current"] == 1.0
        @test Hass.SENSORS["sensor.solis_grid_power_act"] == 2.0

        on_solis_schedule(app, nothing)
        @test Hass.SENSORS["binary_sensor.solis_s_gridcharge"] == "on"
        @test Hass.SENSORS["binary_sensor.solis_s_tcharge"] == "off"

        on_solis_command(app, Dict{String,Any}("new" => "set_c_cur:16"))
        @test regs[43141] == 16
        @test writes[end] == (43141, UInt16[16])
    finally
        Modbus.close!(conn)
        close(server)
        istaskdone(server_task) || schedule(server_task, InterruptException(); error = true)
    end
end
