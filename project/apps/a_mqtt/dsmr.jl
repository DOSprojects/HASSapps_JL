using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

"""DSMR smart-meter MQTT app.

Subscribes to P1, water, and uptime topics, validates and parses telegram fields, applies conversion and tolerance gates,
and publishes the resulting readings to Home Assistant. Topic definitions, tolerances, CRC policy, and timestamp parsing
are kept in the app configuration and helpers; termination removes all registered MQTT topics.

# Main helpers
- `dsmr_accept_p1`: validate telegram shape, timestamp, CRC policy, and rate limits.
- `on_p1`: parse consumption, production, power, voltage, current, and monthly peaks.
- `initialize!`: create per-signal tolerance state retained across telegrams.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# DSMR app: parses the P1 telegrams of the smart meter and publishes the readings to Home Assistant.
#
# The ESP meter reader publishes the telegram as text on MQTT. This app subscribes through the `Mqtt` module, checks the
# telegram, extracts the readings with regular expressions and writes them to the `sensor.dsmr_*` entities, which must
# exist in Home Assistant (the AppDaemon packager creates them). Water meter and uptime are single values.
#
# Sample telegram, kept for reference. The month peak list (0-0:98.1.0) is wrapped here; in the real message it is one line.
#
#   /FLU5\123456789_A
#
#   0-0:96.1.4(50217)
#   0-0:96.1.1(1234567891234567891234567891)
#   0-0:1.0.0(251002214330S)
#   1-0:1.8.1(002304.161*kWh)
#   1-0:1.8.2(005028.787*kWh)
#   1-0:2.8.1(002893.287*kWh)
#   1-0:2.8.2(000887.760*kWh)
#   0-0:96.14.0(0001)
#   1-0:1.4.0(00.007*kW)
#   1-0:1.6.0(251001180000S)(00.806*kW)
#   0-0:98.1.0(13)(1-0:1.6.0)(1-0:1.6.0)
#     (241001000000S)(240921191500S)(04.874*kW)(241101000000W)(241030183000W)(05.042*kW)(241201000000W)(241124211500W)(07.090*kW)
#     (250101000000W)(241225193000W)(06.964*kW)(250201000000W)(250123064500W)(05.336*kW)(250301000000W)(250207174500W)(06.967*kW)
#     (250401000000S)(250322193000W)(05.177*kW)(250501000000S)(250421183000S)(04.276*kW)(250601000000S)(250528174500S)(03.340*kW)
#     (250701000000S)(250601031500S)(02.743*kW)(250801000000S)(250713171500S)(02.730*kW)(250901000000S)(250810170000S)(03.466*kW)
#     (251001000000S)(250927163000S)(03.639*kW)
#   1-0:1.7.0(00.004*kW)
#   1-0:2.7.0(00.000*kW)
#   1-0:21.7.0(00.004*kW)
#   1-0:22.7.0(00.000*kW)
#   1-0:32.7.0(224.3*V)
#   1-0:31.7.0(001.97*A)
#   0-0:96.3.10(1)
#   0-0:17.0.0(999.9*kW)
#   1-0:31.4.0(999*A)
#   0-0:96.13.0()
#   0-1:24.1.0(003)
#   0-1:96.1.1(1234567891234567891234567891)
#   0-1:24.4.0(1)
#   0-1:24.2.3(251002214002S)(05347.848*m3)
#   !C2E7
#   !C2E7
#   !2
#
# Timestamps in the telegram are local time; the letter after them tells summer (S) or winter (W) time, which settles
# the hour that occurs twice when the clock goes back.
using Dates
using TimeZones
using .HA_Core
using .HA_Core.TimeUtil
import .HA_Core: app_config, initialize!, terminate!

# =============================================================================
# CONFIGURATION
# =============================================================================

"Check the CRC of the telegram against the CRC part sent by the meter reader, as in the AppDaemon configuration: off."
const DSMR_CHECK_CRC = false

"Calculate the CRC of the telegram, as in the AppDaemon configuration: off."
const DSMR_CALC_CRC = false

"MQTT topics: topic filter and minimum seconds between two accepted messages."
const DSMR_TOPICS = (
    p1 = (topic = "emon01/dev/p1_raw", interval = 15),
    water = (topic = "emon01/dev/water_cons", interval = 60),
    uptime = (topic = "emon01/info/up_time", interval = 60),
)

"Largest change between two readings of a signal that is not a spike."
const DSMR_TOLERANCE = (
    cons_t1 = 5,
    cons_t2 = 5,
    prod_t1 = 5,
    prod_t2 = 5,
    quart_run = 5,
    power_cons = 5,
    power_prod = 5,
    current = 10,
    voltage = 250,
    sw_tariff = 1,
    sw_pos = 1,
)

"Current time of a time zone; replaced in tests."
const DSMR_CLOCK = Ref{Function}(zone -> Dates.now(zone))

"CRC-16 (polynomial 0xA001) lookup table."
const DSMR_CRC16 = map(0:255) do i
    crc = UInt16(i)
    for _ = 1:8
        crc = iseven(crc) ? crc >> 1 : (crc >> 1) ⊻ 0xa001
    end
    crc
end

# =============================================================================
# APP
# =============================================================================

"""
App that handles the DSMR messages.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppDsmr <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level. The topics, the CRC policy and the spike tolerances are the `DSMR_*` constants.
"""
app_config(::Type{AppDsmr}) = AppConfig(log_file = "/applog/dsmr.log", log_level = "INFO")

"Create the tolerance gates, subscribe the three topics and register a handler per topic."
function initialize!(app::AppDsmr)
    context(app).state[:gates] =
        Dict{Symbol,Any}(key => StepTolerance.in_tolerance(; tolerance) for (key, tolerance) in pairs(DSMR_TOLERANCE))
    Mqtt.add_topic!("dsmr_p1"; DSMR_TOPICS.p1..., accept = dsmr_accept_p1)
    Mqtt.add_topic!("dsmr_water"; DSMR_TOPICS.water...)
    Mqtt.add_topic!("dsmr_uptime"; DSMR_TOPICS.uptime...)
    add_handle!(app, "p1", TrigEvent("mqtt_dsmr_p1"), on_p1)
    add_handle!(app, "water", TrigEvent("mqtt_dsmr_water"), on_water)
    add_handle!(app, "uptime", TrigEvent("mqtt_dsmr_uptime"), on_uptime)
end

"Unsubscribe the three topics."
function terminate!(::AppDsmr)
    for name in ("dsmr_p1", "dsmr_water", "dsmr_uptime")
        Mqtt.delete_topic!(name)
    end
end

# -----------------------------------------------------------------------------
# Telegram check
# -----------------------------------------------------------------------------

"Return the CRC-16 of `txt` as upper case hex text."
function dsmr_crc16(txt::AbstractString)
    crc = 0x0000
    for b in codeunits(txt)
        crc = (DSMR_CRC16[(crc⊻b)&0xff+1] ⊻ (crc >> 8)) & 0xffff
    end
    return uppercase(string(crc; base = 16))
end

"""
Accept a message only when it is a complete telegram: longer than 1100 characters and in four parts split at `!` (text, CRC,
CRC of the ESP and rest); the CRC is checked when `DSMR_CHECK_CRC` is on.

# Arguments
- `topic`: MQTT topic of the message.
- `payload`: text of the message.
"""
function dsmr_accept_p1(topic, payload)
    length(payload) > 1100 || return false
    parts = split(payload, '!')
    length(parts) == 4 || return false
    crc_in = strip(parts[2])
    crc_calc = DSMR_CALC_CRC ? dsmr_crc16(replace(strip(parts[1]) * "\n!", "\n" => "\r\n")) : ""
    DSMR_CHECK_CRC && (crc_in != strip(parts[3]) || crc_in != crc_calc) && return false
    return true
end

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

"Throw a pipeline stop with the type `ERROR` and the message `msg`."
dsmr_fail(msg) = throw(StepBase.PipelineStop(msg, StepBase.ERROR))

"""
Return a parser for timestamps like `251002214330S`: local time of `zone`, with the S or W letter settling the repeated hour
when the clock goes back. The parser gives a Unix timestamp.

# Arguments
- `zone`: time zone of the meter.
"""
function dsmr_tstamp_parser(zone)
    fmt = DateFormat("yymmddHHMMSS")
    return function (text)
        local_time = DateTime(text[1:12], fmt) + Year(2000)
        zoned = try
            ZonedDateTime(local_time, zone)
        catch e
            e isa AmbiguousTimeError || rethrow()
            ZonedDateTime(local_time, zone, endswith(text, "S") ? 1 : 2)
        end
        return datetime2unix(DateTime(zoned, UTC))
    end
end

# -----------------------------------------------------------------------------
# Local Processing Steps
# -----------------------------------------------------------------------------

"""
Parse the 13 month peaks from the telegram buffer and store them in `state.data` as
`[Dict("m" => month, "t" => time, "v" => peak), ...]`.

# Arguments
- `to_tstamp`: timestamp parser, see `dsmr_tstamp_parser`.
- `zone`: time zone of the meter.
"""
function _step_dsmr_month_peaks!(s::StepBase.PipelineState, to_tstamp, zone)
    payload = s.buffer isa AbstractString ? s.buffer : s.data isa AbstractString ? s.data : nothing
    payload === nothing && dsmr_fail("Payload is not a string for month peak parsing")
    found = match(r"0-0:98.1.0\(13\)\(1-0:1.6.0\)\(1-0:1.6.0\)((\((\d{12}[SW])\)\((\d{12}[SW])\)\((\d{2}\.\d{3})\*kW\))*)", payload)
    found === nothing && dsmr_fail("Month peak section not found in payload")
    items = collect(eachmatch(r"\((\d{12}[SW])\)\((\d{12}[SW])\)\((\d{2}\.\d{3})\*kW\)", found.captures[1]))
    isempty(items) && dsmr_fail("Month peak items not found in payload")
    length(items) == 13 || dsmr_fail("Month peak item count invalid: $(length(items))")
    # accepted peak times: from 13 months before to one month after the start of this month
    now_local = DSMR_CLOCK[](zone)
    month_start = datetime2unix(DateTime(now_local - Day(day(now_local) - 1), UTC))
    from, until = month_start - 31 * 13 * 86400, month_start + 31 * 86400
    peaks = Dict{String,Any}[]
    for item in items
        month = Base.parse(Int, item.captures[1][1:4])
        month -= month % 100 == 1 ? 89 : 1
        t = trunc(Int, to_tstamp(item.captures[2]))
        from <= t < until || dsmr_fail("monthpeak $month timestamp $t out of range")
        push!(peaks, Dict{String,Any}("m" => month, "t" => t, "v" => round(Base.parse(Float64, item.captures[3]); digits = 3)))
    end
    s.data = peaks
    return nothing
end

"""
Write the current month peak in `state.data` (`"t"` and `"v"`) to entity `id`, with the peaks and their means as attributes.

# Arguments
- `id`: entity ID.
- `zone`: time zone of the meter.
"""
function _step_dsmr_sensor_peak!(s::StepBase.PipelineState, id::AbstractString, zone)
    value = s.data
    value isa AbstractDict && haskey(value, "t") && haskey(value, "v") ||
        dsmr_fail("Missing timestamp/value payload for peak sensor update")
    month = Base.parse(Int, Dates.format(ZonedDateTime(unix2datetime(value["t"]), zone; from_utc = true), "yymm"))
    qpeaks = get!(() -> Dict{String,Any}[], s.vars, :qpeak)
    n = length(qpeaks)
    meanpeak = n == 13 ? sum(p["v"] for p in qpeaks) / 13 : nothing
    meanpeak === nothing || (s.vars[:meanpeak] = meanpeak)
    push!(qpeaks, Dict{String,Any}("m" => month, "t" => value["t"], "v" => value["v"]))
    runmeanpeak = n == 13 ? sum(p["v"] for p in qpeaks[2:end]) / 13 : nothing
    runmeanpeak === nothing || (s.vars[:runmeanpeak] = runmeanpeak)
    s.data = Dict{String,Any}(
        "state" => value["v"],
        "attr" => Dict{String,Any}("time" => value["t"], "peaks" => qpeaks, "mpeak" => meanpeak, "rpeak" => runmeanpeak),
    )
    Hass.StepHass.set_sensor_attr(; id, state = s)
    return nothing
end

# -----------------------------------------------------------------------------
# Handlers
# -----------------------------------------------------------------------------

"""
Parse one P1 telegram: timestamp, consumption and production per tariff with their totals, power, current, voltage, tariff and
switch position, the quarter-hour run, the month peaks with their means and the gas meter. Readings that are missing or
spikes are skipped.

# Arguments
- `app`: the app.
- `data`: event with the telegram in `data["payload"]`.
"""
function on_p1(app, data)
    ctx = context(app)
    gates = ctx.state[:gates]
    zone = localtime_tz(ctx.store.local_time)
    to_tstamp = dsmr_tstamp_parser(zone)
    s = StepBase.PipelineState(data["payload"]; trig = "dsmr_p1")
    StepBuffer.init_buffer(; state = s)
    # timestamp
    StepBase.section(s; log = true) do
        StepRegex.tstamp_re(; state = s, pattern = r"0-0:1.0.0\((\d{12}[SW])\)", parse = to_tstamp)
        s.data = string(ZonedDateTime(unix2datetime(s.data), zone; from_utc = true))
        Hass.StepHass.set_timestamp(; prefix = "sensor.dsmr", state = s)
    end
    # consumption T1, T2 and total
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:1.8.1\((\d{6}\.\d{3})\*kWh\)", digits = 3)
        gates[:cons_t1](s)
        s.vars[:cons_t1] = s.data
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_cons_t1", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:1.8.2\((\d{6}\.\d{3})\*kWh\)", digits = 3)
        gates[:cons_t2](s)
        s.vars[:cons_t2] = s.data
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_cons_t2", state = s)
    end
    StepBase.section(s; log = true) do
        haskey(s.vars, :cons_t1) && haskey(s.vars, :cons_t2) ||
            throw(StepBase.PipelineStop("cons_t1 and cons_t2 readings missing", StepBase.SILENT))
        s.data = round(s.vars[:cons_t1] + s.vars[:cons_t2]; digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_cons", state = s)
    end
    # production T1, T2 and total
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:2.8.1\((\d{6}\.\d{3})\*kWh\)", digits = 3)
        gates[:prod_t1](s)
        s.vars[:prod_t1] = s.data
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_prod_t1", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:2.8.2\((\d{6}\.\d{3})\*kWh\)", digits = 3)
        gates[:prod_t2](s)
        s.vars[:prod_t2] = s.data
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_prod_t2", state = s)
    end
    StepBase.section(s; log = true) do
        haskey(s.vars, :prod_t1) && haskey(s.vars, :prod_t2) ||
            throw(StepBase.PipelineStop("prod_t1 and prod_t2 readings missing", StepBase.SILENT))
        s.data = round(s.vars[:prod_t1] + s.vars[:prod_t2]; digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_prod", state = s)
    end
    # immediate readings: tariff, power, current, voltage, switch position
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.int_re(; state = s, pattern = r"0-0:96.14.0\((000[12])\)")
        gates[:sw_tariff](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_sw_tariff", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:1.7.0\((\d{2}\.\d{3})\*kW\)", digits = 3)
        gates[:power_cons](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_power_cons", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:2.7.0\((\d{2}\.\d{3})\*kW\)", digits = 3)
        gates[:power_prod](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_power_prod", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:31.7.0\((\d{3}\.\d{2})\*A\)", digits = 3)
        gates[:current](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_current", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:32.7.0\((\d{3}\.\d{1})\*V\)", digits = 3)
        gates[:voltage](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_voltage", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.int_re(; state = s, pattern = r"0-0:96.3.10\(([012])\)")
        gates[:sw_pos](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_sw_pos", state = s)
    end
    # quarter-hourly run and peaks
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        StepRegex.float_re(; state = s, pattern = r"1-0:1.4.0\((\d{2}\.\d{3})\*kW\)", digits = 3)
        gates[:quart_run](s)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_quart_run", state = s)
    end
    StepBase.section(s; log = true, stop = StepBase.SILENT) do
        _step_dsmr_month_peaks!(s, to_tstamp, zone)
        s.vars[:qpeak] = s.data
    end
    StepBase.section(s; log = true) do
        StepRegex.float_and_tstamp_re(;
            state = s,
            pattern = r"1-0:1.6.0\((\d{12}[SW])\)\((\d{2}\.\d{3})\*kW\)",
            digits = 3,
            parse = to_tstamp,
        )
        _step_dsmr_sensor_peak!(s, "sensor.dsmr_elek_quart_month", zone)
    end
    StepBase.section(s; log = true) do
        value = get(s.vars, :meanpeak, nothing)
        value === nothing && throw(StepBase.PipelineStop("meanpeak not available", StepBase.SILENT))
        s.data = value
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_quart_mean", state = s)
    end
    StepBase.section(s; log = true) do
        value = get(s.vars, :runmeanpeak, nothing)
        value === nothing && throw(StepBase.PipelineStop("runmeanpeak not available", StepBase.SILENT))
        s.data = value
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_elek_quart_rmean", state = s)
    end
    # gas meter reading
    StepBase.section(s; log = true) do
        StepRegex.float_and_tstamp_re(; state = s, pattern = r"0-1:24.2.3\((\d{12}[SW])\)\(([\d.]+)\*m3\)", digits = 3, parse = to_tstamp)
        value = s.data
        value isa AbstractDict && haskey(value, "v") && haskey(value, "t") || dsmr_fail("Missing value/time payload for sensor update")
        s.data = Dict{String,Any}("state" => value["v"], "attr" => Dict{String,Any}("time" => value["t"]))
        Hass.StepHass.set_sensor_attr(; id = "sensor.dsmr_gas_cons", state = s)
    end
    return nothing
end

"Publish the water meter reading (`data[\"payload\"]`)."
function on_water(app, data)
    state = StepBase.PipelineState(data["payload"]; trig = "dsmr_water")
    StepBase.section(state; log = true) do
        StepConversion.to_int(; state, value = state.data)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_water_cons", state)
    end
end

"Publish the uptime of the meter reader (`data[\"payload\"]`)."
function on_uptime(app, data)
    state = StepBase.PipelineState(data["payload"]; trig = "dsmr_uptime")
    StepBase.section(state; log = true) do
        StepConversion.to_int(; state, value = state.data)
        Hass.StepHass.set_sensor(; id = "sensor.dsmr_uptime", state)
    end
end
