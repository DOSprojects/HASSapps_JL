using Test
using Dates
using TimeZones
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

isdefined(Main, :Hass) || include(joinpath(@__DIR__, "hass_stub.jl"))

struct DsmrFakeApp <: AbstractApp
    ctx::Any
end

include(joinpath(@__DIR__, "..", "project", "apps", "a_mqtt", "dsmr.jl"))

# The sample telegram of the app, with the month peak list on one line as the meter sends it.
const PEAKS = "(241001000000S)(240921191500S)(04.874*kW)(241101000000W)(241030183000W)(05.042*kW)(241201000000W)(241124211500W)(07.090*kW)" *
              "(250101000000W)(241225193000W)(06.964*kW)(250201000000W)(250123064500W)(05.336*kW)(250301000000W)(250207174500W)(06.967*kW)" *
              "(250401000000S)(250322193000W)(05.177*kW)(250501000000S)(250421183000S)(04.276*kW)(250601000000S)(250528174500S)(03.340*kW)" *
              "(250701000000S)(250601031500S)(02.743*kW)(250801000000S)(250713171500S)(02.730*kW)(250901000000S)(250810170000S)(03.466*kW)" *
              "(251001000000S)(250927163000S)(03.639*kW)"
const PEAK_VALUES = [4.874, 5.042, 7.090, 6.964, 5.336, 6.967, 5.177, 4.276, 3.340, 2.743, 2.730, 3.466, 3.639]
const TELEGRAM = """
/FLU5\\123456789_A

0-0:96.1.4(50217)
0-0:96.1.1(1234567891234567891234567891)
0-0:1.0.0(251002214330S)
1-0:1.8.1(002304.161*kWh)
1-0:1.8.2(005028.787*kWh)
1-0:2.8.1(002893.287*kWh)
1-0:2.8.2(000887.760*kWh)
0-0:96.14.0(0001)
1-0:1.4.0(00.007*kW)
1-0:1.6.0(251001180000S)(00.806*kW)
0-0:98.1.0(13)(1-0:1.6.0)(1-0:1.6.0)$PEAKS
1-0:1.7.0(00.004*kW)
1-0:2.7.0(00.000*kW)
1-0:21.7.0(00.004*kW)
1-0:22.7.0(00.000*kW)
1-0:32.7.0(224.3*V)
1-0:31.7.0(001.97*A)
0-0:96.3.10(1)
0-0:17.0.0(999.9*kW)
1-0:31.4.0(999*A)
0-0:96.13.0()
0-1:24.1.0(003)
0-1:96.1.1(1234567891234567891234567891)
0-1:24.4.0(1)
0-1:24.2.3(251002214002S)(05347.848*m3)
!C2E7
!C2E7
!2"""

new_app() = DsmrFakeApp((;
    state = Dict{Symbol,Any}(
        :gates => Dict{Symbol,Any}(
            key => StepTolerance.in_tolerance(; tolerance)
            for (key, tolerance) in pairs(DSMR_TOLERANCE)
        ),
    ),
    store = (; local_time = HA_Core.TimeUtil.LocalTime("Europe/Brussels")),
))

@testset "dsmr" begin
    zone = TimeZone("Europe/Brussels")
    # fixed clock: the peaks of the sample are within 13 months of October 2025
    DSMR_CLOCK[] = z -> ZonedDateTime(DateTime(2025, 10, 15, 12), z)

    @testset "crc" begin
        @test dsmr_crc16("123456789") == "BB3D"
        @test dsmr_crc16("") == "0"
    end

    @testset "accept" begin
        @test dsmr_accept_p1("t", TELEGRAM)
        @test !dsmr_accept_p1("t", "short")
        @test !dsmr_accept_p1("t", TELEGRAM * "!extra")                              # five parts
        @test !dsmr_accept_p1("t", replace(TELEGRAM, "!C2E7\n!C2E7\n!2" => "C2E7"))  # no CRC part
    end

    @testset "timestamps" begin
        to_tstamp = dsmr_tstamp_parser(zone)
        @test to_tstamp("251002214330S") == 1759434210.0                             # 21:43:30 at UTC+2
        @test to_tstamp("251231120000W") == 1767178800.0                             # 12:00:00 at UTC+1
        @test to_tstamp("251026023000S") == to_tstamp("251026023000W") - 3600        # the hour that occurs twice
    end

    @testset "telegram" begin
        empty!(Hass.SENSORS)
        empty!(Hass.ATTRIBUTES)
        app = new_app()
        on_p1(app, Dict("topic" => "emon01/dev/p1_raw", "payload" => TELEGRAM))
        s = Hass.SENSORS
        @test s["sensor.dsmr_timestamp"] == "2025-10-02T21:43:30+02:00"
        # the first reading of a gated signal is only stored, so no totals either
        @test !haskey(s, "sensor.dsmr_elek_cons_t1") && !haskey(s, "sensor.dsmr_elek_cons")
        @test !haskey(s, "sensor.dsmr_power_cons") && !haskey(s, "sensor.dsmr_elek_voltage")
        # values without a gate are published at once
        @test s["sensor.dsmr_gas_cons"] == 5347.848
        @test Hass.ATTRIBUTES["sensor.dsmr_gas_cons"]["time"] == 1759434002
        month = s["sensor.dsmr_elek_quart_month"]
        @test month == 0.806
        peaks = Hass.ATTRIBUTES["sensor.dsmr_elek_quart_month"]["peaks"]
        @test length(peaks) == 14 && peaks[1]["m"] == 2409 && peaks[1]["v"] == 4.874 && peaks[14]["m"] == 2510
        @test Hass.ATTRIBUTES["sensor.dsmr_elek_quart_month"]["time"] == 1759334400
        @test s["sensor.dsmr_elek_quart_mean"] ≈ sum(PEAK_VALUES) / 13
        @test s["sensor.dsmr_elek_quart_rmean"] ≈ (sum(PEAK_VALUES) - 4.874 + 0.806) / 13
        @test Hass.ATTRIBUTES["sensor.dsmr_elek_quart_month"]["mpeak"] ≈ sum(PEAK_VALUES) / 13

        # the second telegram confirms the gates
        on_p1(app, Dict("topic" => "emon01/dev/p1_raw", "payload" => TELEGRAM))
        @test s["sensor.dsmr_elek_cons_t1"] == 2304.161
        @test s["sensor.dsmr_elek_cons_t2"] == 5028.787
        @test s["sensor.dsmr_elek_cons"] == 7332.948
        @test s["sensor.dsmr_elek_prod_t1"] == 2893.287
        @test s["sensor.dsmr_elek_prod_t2"] == 887.76
        @test s["sensor.dsmr_elek_prod"] == 3781.047
        @test s["sensor.dsmr_elek_sw_tariff"] == 1
        @test s["sensor.dsmr_power_cons"] == 0.004
        @test s["sensor.dsmr_power_prod"] == 0.0
        @test s["sensor.dsmr_elek_current"] == 1.97
        @test s["sensor.dsmr_elek_voltage"] == 224.3
        @test s["sensor.dsmr_elek_sw_pos"] == 1
        @test s["sensor.dsmr_elek_quart_run"] == 0.007
    end

    @testset "spike and bad telegram" begin
        empty!(Hass.SENSORS)
        app = new_app()
        on_p1(app, Dict("payload" => TELEGRAM))
        on_p1(app, Dict("payload" => TELEGRAM))
        empty!(Hass.SENSORS)
        spike = replace(TELEGRAM, "1-0:32.7.0(224.3*V)" => "1-0:32.7.0(999.9*V)")
        on_p1(app, Dict("payload" => spike))
        @test !haskey(Hass.SENSORS, "sensor.dsmr_elek_voltage")                      # outside the tolerance of the last value
        @test Hass.SENSORS["sensor.dsmr_elek_current"] == 1.97
        # a section that fails does not stop the others
        missing_cons = replace(TELEGRAM, "1-0:1.8.1(002304.161*kWh)\n" => "")
        empty!(Hass.SENSORS)
        on_p1(app, Dict("payload" => missing_cons))
        @test !haskey(Hass.SENSORS, "sensor.dsmr_elek_cons_t1") && !haskey(Hass.SENSORS, "sensor.dsmr_elek_cons")
        @test Hass.SENSORS["sensor.dsmr_elek_prod"] == 3781.047
        # a month peak list with the wrong number of items is skipped without a log line, as in the Python app
        short = replace(TELEGRAM, "(251001000000S)(250927163000S)(03.639*kW)" => "")
        empty!(Hass.SENSORS)
        @test_logs on_p1(app, Dict("payload" => short))
        @test !haskey(Hass.SENSORS, "sensor.dsmr_elek_quart_mean") && Hass.SENSORS["sensor.dsmr_gas_cons"] == 5347.848
    end

    @testset "water and uptime" begin
        empty!(Hass.SENSORS)
        on_water(new_app(), Dict("payload" => "1234"))
        on_uptime(new_app(), Dict("payload" => "86400"))
        @test Hass.SENSORS["sensor.dsmr_water_cons"] == 1234 && Hass.SENSORS["sensor.dsmr_uptime"] == 86400
        @test_logs (:error, r"dsmr_water.*conversion failed") on_water(new_app(), Dict("payload" => "abc"))
        push!(Hass.MISSING_ENTITIES, "sensor.dsmr_water_cons")
        @test_logs (:error, r"dsmr_water.*not found") on_water(new_app(), Dict("payload" => "1"))
        empty!(Hass.MISSING_ENTITIES)
    end
end
