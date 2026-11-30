using Test, HTTP, JSON3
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

isdefined(Main, :HttpCall) || include(joinpath(@__DIR__, "..", "base", "integrations", "http_call", "http_call.jl"))
isdefined(Main, :Hass) || include(joinpath(@__DIR__, "hass_stub.jl"))

struct OmFakeApp <: AbstractApp
    ctx::Any
end

include(joinpath(@__DIR__, "..", "project", "apps", "a_http", "openmeteo.jl"))

@testset "openmeteo" begin
    port = 18126
    mode = Ref(:ok)
    seen = Dict{String,String}()
    hours(day) = ["2026-11-$(day)T$(lpad(h, 2, '0')):00" for h in 0:23]
    weather = Dict(
        "current" => Dict(
            "temperature_2m" => 12.3, "relative_humidity_2m" => 80, "dew_point_2m" => 9.1, "weather_code" => 3,
            "wind_direction_10m" => 90, "cloud_cover" => 55, "wind_speed_10m" => 14.5, "visibility" => nothing,
        ),
        "hourly" => Dict("time" => [hours(14); hours(15)], "cloud_cover" => [collect(1:24); collect(101:124)]),
    )
    air = Dict("current" => Dict("european_aqi" => 21, "pm10" => 8.5, "birch_pollen" => 0.0, "dust" => nothing))
    server = HTTP.serve!("127.0.0.1", port) do req
        path = HTTP.URI(req.target).path
        seen[path] = req.target
        mode[] == :fail && return HTTP.Response(500; body = "boom")
        mode[] == :text && return HTTP.Response(200; body = "not json")
        HTTP.Response(200; body = JSON3.write(path == "/weather" ? weather : air))
    end
    OMETEO_ENDPOINTS[] = (weather = "http://127.0.0.1:$port/weather", air = "http://127.0.0.1:$port/air")
    app = OmFakeApp((; config = app_config(AppOpenMeteo), state = Dict{Symbol,Any}(), store = (; local_time = HA_Core.TimeUtil.LocalTime("Europe/Brussels"), config = Dict("location" => Dict("latitude" => 51.12, "longitude" => 3.6667)))))
    where_ = ["latitude" => 51.12, "longitude" => 3.6667]
    app.ctx.state[:weather_query] = [where_..., "tilt" => 47, "azimuth" => 60, "current" => join(OMETEO_WEATHER_FIELDS, ","), "hourly" => "cloud_cover"]
    app.ctx.state[:air_query] = [where_..., "current" => join(first.(OMETEO_AIR_SENSORS), ",")]
    reset() = (empty!(Hass.SENSORS); empty!(Hass.ATTRIBUTES))

    try
        @testset "weather" begin
            reset()
            on_weather(app, Dict{String,Any}())
            S = Hass.SENSORS
            @test S["sensor.ometeo_temp"] == 12.3 && S["sensor.ometeo_humidity"] == 80 && S["sensor.ometeo_wid"] == 3
            @test S["sensor.ometeo_windspeed"] == 14.5
            @test S["sensor.ometeo_winddirection"] == 90 && S["sensor.ometeo_windcardinal"] == "E"
            @test haskey(S, "sensor.ometeo_timestamp")
            @test !haskey(S, "sensor.ometeo_visibility")          # null value
            @test !haskey(S, "sensor.ometeo_pressure")            # not in the answer
            @test S["sensor.ometeo_clouds"] == 55
            attr = Hass.ATTRIBUTES["sensor.ometeo_clouds"]
            @test length(attr["today"]) == 24 && attr["today"][1] == 1 && attr["today"][24] == 24
            @test attr["tomorrow"][1] == 101 && attr["tomorrow"][24] == 124
            target = seen["/weather"]
            @test occursin("latitude=51.12", target) && occursin("longitude=3.6667", target)
            @test occursin("tilt=47", target) && occursin("azimuth=60", target) && occursin("hourly=cloud_cover", target)
            @test occursin("wind_gusts_10m", target) && occursin("terrestrial_radiation", target)
        end

        @testset "air" begin
            reset()
            on_air(app, Dict{String,Any}())
            S = Hass.SENSORS
            @test S["sensor.oairq_quality"] == 21 && S["sensor.oairq_pm10"] == 8.5 && S["sensor.oairq_p_berk"] == 0.0
            @test !haskey(S, "sensor.oairq_dust") && !haskey(S, "sensor.oairq_co")
            @test occursin("latitude=51.12", seen["/air"]) && occursin("european_aqi", seen["/air"])
        end

        @testset "failures" begin
            reset()
            mode[] = :fail
            @test_logs (:error, r"OpenMeteo openmeteo_weather: HTTP request failed") on_weather(app, Dict{String,Any}())
            @test_logs (:error, r"OpenMeteo openmeteo_air: HTTP request failed") on_air(app, Dict{String,Any}())
            mode[] = :text
            @test_logs (:error, r"the answer is no JSON object") on_weather(app, Dict{String,Any}())
            @test isempty(Hass.SENSORS)
            mode[] = :ok
            @test_throws KeyError on_weather(OmFakeApp((; config = app.ctx.config, state = Dict{Symbol,Any}())), Dict{String,Any}())
        end
    finally
        close(server)
    end
end
