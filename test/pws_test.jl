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


# Stub for the Hass module: records the sensors the app publishes.
isdefined(Main, :Hass) || include(joinpath(@__DIR__, "hass_stub.jl"))

struct FakeApp <: AbstractApp
    ctx::Any
end

include(joinpath(@__DIR__, "..", "project", "apps", "a_http", "pws.jl"))

@testset "pws" begin
    @test dewpoint(20.0, 50.0, 1) == 9.3
    @test windchill(10.0, 5.0, 1) == 10.0
    @test windchill(0.0, 20.0, 1) < 0.0

    app = FakeApp((; config = app_config(AppPws), state = Dict{Symbol,Any}()))
    data = Dict{String,Any}(
        "dateutc" => "2026-11-03 10:00:00", "tempinf" => "68.0", "humidityin" => "50",
        "tempf" => "50.0", "humidity" => "80", "baromrelin" => "29.92", "winddir" => "90",
        "windspeedmph" => "10.0", "windgustmph" => "20.0", "dailyrainin" => "1.0",
        "uv" => "3", "wh65batt" => "0", "vpd" => "bad",
    )
    on_pws(app, data)
    s = Hass.SENSORS
    @test s["sensor.pws_timestamp"] == "2026-11-03T10:00:00+00:00"
    @test s["sensor.pws_in_temp"] == 20.0
    @test s["sensor.pws_out_temp"] == 10.0
    @test s["sensor.pws_out_humidity"] == 80
    @test s["sensor.pws_out_pressure"] == round(29.92 * 33.8639)
    @test s["sensor.pws_out_windcardinal"] == "E"
    @test s["sensor.pws_out_windspeed"] == round(10 / 0.62150404; digits=1)
    @test s["sensor.pws_out_windspeed_mean"] == s["sensor.pws_out_windspeed"]
    @test s["sensor.pws_out_rain_d"] == 25.4
    @test s["sensor.pws_out_batt"] == 90
    @test !haskey(s, "sensor.pws_out_vpd")      # invalid value skipped
    @test !haskey(s, "sensor.pws_out_rain_h")   # missing field skipped

    @testset "refresh time" begin
        @test !haskey(s, "sensor.pws_refresh")   # the first post only stores the time
        sleep(0.3)
        on_pws(app, data)
        @test 0.2 <= s["sensor.pws_refresh"] < 5
    end
end
