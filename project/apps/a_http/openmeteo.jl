using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

"""Open-Meteo weather and air-quality app.

Polls the configured Open-Meteo endpoints for the project location and publishes mapped weather, radiation, and air-quality
values. Timer handlers fetch each service independently; missing response fields leave their existing Home Assistant state
unchanged. Static endpoint, sensor, and conversion tables define the output contract.

# Lifecycle
- `initialize!`: build the queries into `ctx.state` and register weather and air-quality timers.
- `on_weather` and `on_air`: fetch, decode, and publish each service response.

# Configuration
- `app_config`: log file, the `panel` orientation (`tilt`, `azimuth`) and the `http` settings (`timeout`, `retries`, `retry_delay`, `fail_after`, `retry`, `retry_max`) passed to `HttpCall`.
- `OMETEO_ENDPOINTS`: service URLs.
- `OMETEO_WEATHER_FIELDS`, `OMETEO_WEATHER_SENSORS` and `OMETEO_AIR_SENSORS`: requested fields and the sensor each field is written to.

# Helpers
- `ometeo_fetch`: fetch one service into a pipeline run.
- `_step_ometeo_cloud`: the hourly cloud cover attributes.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Open-Meteo app: polls the weather and air quality services and publishes the readings to Home Assistant.
#
# Every few minutes the app fetches the current weather and the air quality for the project location with the `HttpCall`
# module and writes the values to the `sensor.ometeo_*` and `sensor.oairq_*` entities, which must exist in Home Assistant
# (the AppDaemon packager creates them). A reading that is missing or `null` in the answer leaves its sensor alone.
using .HA_Core
using .HA_Core.TimeUtil
import .HA_Core: app_config, initialize!

# =============================================================================
# CONFIGURATION
# =============================================================================

"Services to poll; replaced in tests."
const OMETEO_ENDPOINTS =
    Ref((weather = "https://api.open-meteo.com/v1/forecast", air = "https://air-quality-api.open-meteo.com/v1/air-quality"))

"Current weather fields to request."
const OMETEO_WEATHER_FIELDS = (
    "temperature_2m",
    "relative_humidity_2m",
    "dew_point_2m",
    "apparent_temperature",
    "precipitation_probability",
    "precipitation",
    "weather_code",
    "pressure_msl",
    "surface_pressure",
    "cloud_cover",
    "visibility",
    "evapotranspiration",
    "et0_fao_evapotranspiration",
    "wind_speed_10m",
    "wind_direction_10m",
    "wind_gusts_10m",
    "soil_temperature_0cm",
    "soil_moisture_0_to_1cm",
    "uv_index",
    "uv_index_clear_sky",
    "cape",
    "freezing_level_height",
    "shortwave_radiation",
    "direct_radiation",
    "diffuse_radiation",
    "direct_normal_irradiance",
    "global_tilted_irradiance",
    "terrestrial_radiation",
)

"Weather field of the answer => sensor that gets it."
const OMETEO_WEATHER_SENSORS = (
    "temperature_2m" => "sensor.ometeo_temp",
    "relative_humidity_2m" => "sensor.ometeo_humidity",
    "dew_point_2m" => "sensor.ometeo_dewpoint",
    "apparent_temperature" => "sensor.ometeo_tempf",
    "precipitation_probability" => "sensor.ometeo_precipitation_prob",
    "precipitation" => "sensor.ometeo_precipitation",
    "weather_code" => "sensor.ometeo_wid",
    "pressure_msl" => "sensor.ometeo_pressure",
    "visibility" => "sensor.ometeo_visibility",
    "evapotranspiration" => "sensor.ometeo_evapotransp",
    "et0_fao_evapotranspiration" => "sensor.ometeo_evapotransp_et0",
    "wind_speed_10m" => "sensor.ometeo_windspeed",
    "wind_gusts_10m" => "sensor.ometeo_windgust",
    "soil_temperature_0cm" => "sensor.ometeo_temperature_soil0",
    "soil_moisture_0_to_1cm" => "sensor.ometeo_moisture_soil01",
    "uv_index" => "sensor.ometeo_uvi",
    "cape" => "sensor.ometeo_cape",
    "freezing_level_height" => "sensor.ometeo_height_freeze",
    "shortwave_radiation" => "sensor.ometeo_shortwave_radiation",
    "direct_radiation" => "sensor.ometeo_direct_radiation",
    "diffuse_radiation" => "sensor.ometeo_diffuse_radiation",
    "direct_normal_irradiance" => "sensor.ometeo_direct_normal_irradiance",
    "global_tilted_irradiance" => "sensor.ometeo_global_tilted_irradiance",
    "terrestrial_radiation" => "sensor.ometeo_terrestrial_radiation",
)

"Air quality field to request and of the answer => sensor that gets it."
const OMETEO_AIR_SENSORS = (
    "european_aqi" => "sensor.oairq_quality",
    "european_aqi_pm10" => "sensor.oairq_quality_pm10",
    "european_aqi_pm2_5" => "sensor.oairq_quality_pm2_5",
    "european_aqi_nitrogen_dioxide" => "sensor.oairq_quality_no2",
    "european_aqi_sulphur_dioxide" => "sensor.oairq_quality_so2",
    "european_aqi_ozone" => "sensor.oairq_quality_o3",
    "pm10" => "sensor.oairq_pm10",
    "pm2_5" => "sensor.oairq_pm2_5",
    "carbon_monoxide" => "sensor.oairq_co",
    "carbon_dioxide" => "sensor.oairq_co2",
    "nitrogen_dioxide" => "sensor.oairq_no2",
    "sulphur_dioxide" => "sensor.oairq_so2",
    "ammonia" => "sensor.oairq_nh3",
    "ozone" => "sensor.oairq_o3",
    "aerosol_optical_depth" => "sensor.oairq_od_aerosol",
    "dust" => "sensor.oairq_dust",
    "alder_pollen" => "sensor.oairq_p_els",
    "birch_pollen" => "sensor.oairq_p_berk",
    "grass_pollen" => "sensor.oairq_p_gras",
    "mugwort_pollen" => "sensor.oairq_p_bijvoet",
)

# =============================================================================
# APP
# =============================================================================

"""
App that polls Open-Meteo.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppOpenMeteo <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level, the solar panel orientation in degrees (`settings.panel`: `tilt` and `azimuth`,
used for the tilted irradiance), and the settings of the HTTP calls (`settings.http`): `timeout` and `retries` with `retry_delay`
per request, and `fail_after`, `retry` and `retry_max` for the host window.
"""
app_config(::Type{AppOpenMeteo}) = AppConfig(
    log_file = "/applog/openmeteo.log",
    log_level = "INFO",
    # HTTP call: timeout and pause between extra GET attempts in s, extra attempts, and the host window (calls in a row without an answer, first and largest skip time in s).
    settings = (;
        panel = (; tilt = 47, azimuth = 60),
        http = (; timeout = 8, retries = 1, retry_delay = 2, fail_after = 3, retry = 5, retry_max = 120),
    ),
)

"""
Build the weather and air-quality queries from the project location and the panel settings into `ctx.state` (`:weather_query`, `:air_query`), 
then register the weather timer (every 661 s) and the air-quality timer (every 662 s, one second later).
A missing `[location]` table or key throws a `KeyError`.
"""
function initialize!(app::AppOpenMeteo)
    ctx = context(app)
    location = ctx.store.config["location"]
    where_ = ["latitude" => location["latitude"], "longitude" => location["longitude"]]
    panel = ctx.config.settings.panel
    ctx.state[:weather_query] = [
        where_...,
        "tilt" => panel.tilt,
        "azimuth" => panel.azimuth,
        "current" => join(OMETEO_WEATHER_FIELDS, ","),
        "hourly" => "cloud_cover",
    ]
    ctx.state[:air_query] = [where_..., "current" => join(first.(OMETEO_AIR_SENSORS), ",")]
    add_handle!(app, "weather", TrigEvery(0, 610), on_weather)
    add_handle!(app, "air", TrigEvery(10, 610), on_air)
end

# -----------------------------------------------------------------------------
# Steps and helpers
# -----------------------------------------------------------------------------

"""
Fetch one service into a new run.

# Arguments
- `trig::AbstractString`: name of the run, used in log lines.
- `url::AbstractString`: service URL.
- `query`: query parameters of the request.
- `http`: `settings.http` of the app, passed on to `HttpCall.StepHttpCall.fetch_http`.

# Returns
The run with the answer in `data` and the current values in `buffer`, or `nothing` when the request or the answer failed.
"""
function ometeo_fetch(trig::AbstractString, url::AbstractString, query, http)
    s = StepBase.PipelineState(nothing; trig)
    StepBase.section(s) do
        HttpCall.StepHttpCall.fetch_http(; url = url, state = s, query, http...)
    end
    if s.stop != StepBase.OK
        @error("OpenMeteo $trig: $(s.msg)")
        return nothing
    end
    if !(s.data isa AbstractDict)
        @error("OpenMeteo $trig: the answer is no JSON object: $(first(repr(s.data), 200))")
        return nothing
    end
    s.vars[:payload] = s.data
    s.buffer = get(s.data, "current", Dict{String,Any}())
    return s
end

# -----------------------------------------------------------------------------
# Local processing steps
# -----------------------------------------------------------------------------

"Step: the cloud cover in `data` with the hourly cloud cover of today and tomorrow as attributes (24 values each)."
function _step_ometeo_cloud(s::StepBase.PipelineState)
    attr = Dict{String,Any}("today" => Any[nothing for _ = 1:24], "tomorrow" => Any[nothing for _ = 1:24])
    payload = get(s.vars, :payload, nothing)
    hourly = payload isa AbstractDict ? get(payload, "hourly", nothing) : nothing
    times = hourly isa AbstractDict ? get(hourly, "time", nothing) : nothing
    clouds = hourly isa AbstractDict ? get(hourly, "cloud_cover", nothing) : nothing
    if times isa AbstractVector && clouds isa AbstractVector
        # the first two dates of the answer are today and tomorrow
        dates = String[]
        for one_time in times
            one_time isa AbstractString && occursin('T', one_time) || continue
            date = first(split(one_time, 'T'; limit = 2))
            date in dates || push!(dates, date)
            length(dates) >= 2 && break
        end
        for (one_time, cloud) in zip(times, clouds)
            one_time isa AbstractString && occursin('T', one_time) || continue
            date, clock = split(one_time, 'T'; limit = 2)
            length(clock) >= 5 || continue
            hour = tryparse(Int, clock[1:2])
            hour !== nothing && 0 <= hour <= 23 || continue
            if length(dates) >= 1 && date == dates[1]
                attr["today"][hour+1] = cloud
            elseif length(dates) >= 2 && date == dates[2]
                attr["tomorrow"][hour+1] = cloud
            end
        end
    end
    s.data = Dict{String,Any}("state" => s.data, "attr" => attr)
    return nothing
end

# -----------------------------------------------------------------------------
# Handlers
# -----------------------------------------------------------------------------

"""
Fetch the current weather and publish every mapped field, the cloud cover with the hourly forecast, and the wind direction as degrees and text.

# Arguments
- `app`: the app.
- `data`: unused timer payload.
"""
function on_weather(app, data)
    settings = context(app).config.settings
    s = ometeo_fetch("openmeteo_weather", OMETEO_ENDPOINTS[].weather, context(app).state[:weather_query], settings.http)
    s === nothing && return nothing
    ts = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(ts; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.ometeo", state = ts)
    end
    for (field, sensor) in OMETEO_WEATHER_SENSORS
        StepBase.section(s; log = true) do
            StepBuffer.dict_get(; state = s, key = field, stoptype = StepBase.SILENT)
            Hass.StepHass.set_sensor(; id = sensor, state = s)
        end
    end
    StepBase.section(s; log = true) do
        StepBuffer.dict_get(; state = s, key = "cloud_cover", stoptype = StepBase.SILENT)
        _step_ometeo_cloud(s)
        Hass.StepHass.set_sensor_attr(; id = "sensor.ometeo_clouds", state = s)
    end
    StepBase.section(s; log = true) do
        StepBuffer.dict_get(; state = s, key = "wind_direction_10m", stoptype = StepBase.SILENT)
        Hass.StepHass.set_sensor(; id = "sensor.ometeo_winddirection", state = s)
        StepConversion.to_compass(; state = s)
        Hass.StepHass.set_sensor(; id = "sensor.ometeo_windcardinal", state = s)
    end
    return nothing
end

"""
Fetch the current air quality and publish every mapped field.

# Arguments
- `app`: the app.
- `data`: unused timer payload.
"""
function on_air(app, data)
    settings = context(app).config.settings
    s = ometeo_fetch("openmeteo_air", OMETEO_ENDPOINTS[].air, context(app).state[:air_query], settings.http)
    s === nothing && return nothing
    ts = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(ts; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.ometeo", state = ts)
    end
    for (field, sensor) in OMETEO_AIR_SENSORS
        StepBase.section(s; log = true) do
            StepBuffer.dict_get(; state = s, key = field, stoptype = StepBase.SILENT)
            Hass.StepHass.set_sensor(; id = sensor, state = s)
        end
    end
    return nothing
end
