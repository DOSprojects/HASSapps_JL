using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

"""Personal weather station app.

Receives station posts through `HttpListen`, converts imperial measurements and timestamps, calculates derived weather
values, and publishes the results to Home Assistant. `initialize!` registers the HTTP endpoint; `on_pws` parses fields,
performs calculations, and publishes independent sensor values while skipping missing or invalid fields.

# Main helpers
- `read_field`: validate and convert one incoming field.
- `StepBase.apply_function!`: run derived calculations inside isolated pipeline sections.
- `rolling_mean!`: maintain bounded wind and gust averages in app state.
- `dewpoint` and `windchill`: derived weather values.

# Configuration
- `app_config`: log file, the HTTP `endpoint` served by `HttpListen` and the number of `average_points` of the rolling wind averages.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Personal weather station app.
#
# Receives the station posts from HttpListen and publishes the converted values to Home Assistant.
using .HA_Core
import .HA_Core: app_config, initialize!, terminate!

# =============================================================================
# APP
# =============================================================================

"""
App that handles the weather station posts.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppPws <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level, the endpoint served by `HttpListen` (`settings.endpoint`: `path`, `method`
and `interval`; accepted requests fire the event `"http_pws"`) and the number of readings in the rolling wind averages
(`settings.average_points`).
"""
app_config(::Type{AppPws}) = AppConfig(
    log_file = "/applog/pws.log",
    log_level = "INFO",
    settings = (; average_points = 10, endpoint = (; path = "pwsdata", method = "POST", interval = 60)),
)

"Register the HTTP endpoint and the handler of its events."
function initialize!(app::AppPws)
    HttpListen.add_endpoint!("pws"; context(app).config.settings.endpoint...)
    add_handle!(app, "pws", TrigEvent("http_pws"), on_pws)
end

"Remove the HTTP endpoint."
terminate!(::AppPws) = HttpListen.delete_endpoint!("pws")

# -----------------------------------------------------------------------------
# Calculations
# -----------------------------------------------------------------------------

"""
Dewpoint in degrees Celsius from temperature and relative humidity (Magnus formula), rounded to `digits` decimals.

# Arguments
- `temp::Real`: temperature in degrees Celsius.
- `hum::Real`: relative humidity in percent, above 0.
- `digits::Integer`: decimals of the result.
"""
function dewpoint(temp::Real, hum::Real, digits::Integer)
    hum > 0 || error("Invalid humidity for dewpoint: $hum")
    a = 17.27
    b = 237.7
    alpha = a * temp / (b + temp) + log(hum / 100)
    return round(b * alpha / (a - alpha); digits)
end

"""
Wind chill in degrees Celsius, rounded to `digits` decimals; the temperature itself below a wind speed of 8.1 km/h.

# Arguments
- `temp::Real`: temperature in degrees Celsius.
- `wind::Real`: wind speed in km/h.
- `digits::Integer`: decimals of the result.
"""
function windchill(temp::Real, wind::Real, digits::Integer)
    wind < 8.1 && return round(temp; digits)
    return round(13.12 + 0.6215 * temp - 11.37 * wind^0.16 + 0.3965 * temp * wind^0.16; digits)
end

"""
Add `value` to the readings stored under `key` in the app state, keep the last `settings.average_points` and return their mean.

# Arguments
- `app`: the app.
- `key::Symbol`: state key of the readings, e.g. `:wind`.
- `value::Real`: new reading.
"""
function rolling_mean!(app, key::Symbol, value::Real)
    values = get!(() -> Float64[], context(app).state, key)
    push!(values, value)
    length(values) > context(app).config.settings.average_points && popfirst!(values)
    return round(sum(values) / length(values); digits = 1)
end

"""
Convert and publish one post of the weather station: every field on its own sensor, plus dewpoints, wind compass point,
rolling wind means and wind chill. Missing or invalid fields are skipped.

# Arguments
- `app`: the app.
- `data`: payload of the post.
"""
function on_pws(app, data)
    state = StepBase.PipelineState(data; trig = "pws")
    StepBuffer.init_buffer(; state)
    # timestamp
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "dateutc")
        StepConversion.timestr_to_tstamp(; state, value = state.data, pattern = "yyyy-mm-dd HH:MM:SS")
        StepConversion.tstamp_to_timestr(; state, value = state.data)
        Hass.StepHass.set_timestamp(; prefix = "sensor.pws", state = state)
    end
    # indoor temperature, humidity and dewpoint
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "tempinf")
        StepConversion.float_o_scale(; state, value = state.data, offset1 = -32, scale = 1 / 1.8, offset2 = 0, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_in_temp", state = state)
    end
    t_in = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "humidityin")
        StepConversion.to_int(; state, value = state.data)
        Hass.StepHass.set_sensor(; id = "sensor.pws_in_humidity", state = state)
    end
    h_in = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBase.apply_function!(state, state.data, dewpoint, t_in, h_in, 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_in_dewpoint", state = state)
    end
    # outdoor temperature, humidity and dewpoint
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "tempf")
        StepConversion.float_o_scale(; state, value = state.data, offset1 = -32, scale = 1 / 1.8, offset2 = 0, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_temp", state = state)
    end
    t_out = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "humidity")
        StepConversion.to_int(; state, value = state.data)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_humidity", state = state)
    end
    h_out = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBase.apply_function!(state, state.data, dewpoint, t_out, h_out, 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_dewpoint", state = state)
    end
    # barometric pressure
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "baromrelin")
        StepConversion.float_scale(; state, value = state.data, scale = 33.8639, digits = 0)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_pressure", state = state)
    end
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "baromabsin")
        StepConversion.float_scale(; state, value = state.data, scale = 33.8639, digits = 0)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_pressure_a", state = state)
    end
    # wind direction, speed, gust and chill
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "winddir")
        StepConversion.to_int(; state, value = state.data)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_winddirection", state = state)
    end
    dir = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBase.apply_function!(state, state.data, StepConversion.compass_point, dir)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_windcardinal", state = state)
    end
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "windspeedmph")
        StepConversion.float_scale(; state, value = state.data, scale = 1 / 0.62150404, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_windspeed", state = state)
    end
    wind = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBase.apply_function!(state, state.data, v -> rolling_mean!(app, :wind, v), wind)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_windspeed_mean", state = state)
    end
    StepBase.section(state; log = true) do
        StepBase.apply_function!(state, state.data, windchill, t_out, wind, 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_windchill", state = state)
    end
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "windgustmph")
        StepConversion.float_scale(; state, value = state.data, scale = 1 / 0.62150404, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_windgust", state = state)
    end
    gust = state.stop == StepBase.OK ? state.data : nothing
    StepBase.section(state; log = true) do
        StepBase.apply_function!(state, state.data, v -> rolling_mean!(app, :gust, v), gust)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_windgust_mean", state = state)
    end
    # rain and precipitation
    for (key, sensor) in (
        ("maxdailygust", "sensor.pws_out_windgust_d"),
        ("rainratein", "sensor.pws_out_rain"),
        ("eventrainin", "sensor.pws_out_rain_evt"),
        ("hourlyrainin", "sensor.pws_out_rain_h"),
        ("dailyrainin", "sensor.pws_out_rain_d"),
        ("weeklyrainin", "sensor.pws_out_rain_w"),
        ("monthlyrainin", "sensor.pws_out_rain_m"),
        ("yearlyrainin", "sensor.pws_out_rain_y"),
        ("totalrainin", "sensor.pws_out_rain_t"),
    )
        StepBase.section(state; log = true) do
            StepBuffer.dict_get(; state, key)
            StepConversion.float_scale(; state, value = state.data, scale = 25.4, digits = 1)
            Hass.StepHass.set_sensor(; id = sensor, state = state)
        end
    end
    # solar radiation, UV index, vapor pressure deficit and battery
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "solarradiation")
        StepConversion.to_float(; state, value = state.data, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_solrad", state = state)
    end
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "uv")
        StepConversion.to_int(; state, value = state.data)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_uvi", state = state)
    end
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "vpd")
        StepConversion.float_scale(; state, value = state.data, scale = 33.8639, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_vpd", state = state)
    end
    StepBase.section(state; log = true) do
        StepBuffer.dict_get(; state, key = "wh65batt")
        StepConversion.to_int(; state, value = state.data)
        state.data = 90 - state.data * 100
        Hass.StepHass.set_sensor(; id = "sensor.pws_out_batt", state = state)
    end
    return nothing
end
