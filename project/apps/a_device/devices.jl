"""Configured pond devices and wind-based controller.

Builds RF-backed pond devices from `AppConfig.settings`, routes their command helpers to the shared `Device` module,
publishes device state after Home Assistant connects, and evaluates PWS/Open-Meteo wind thresholds for automatic pump,
UV-lamp, and air-device requests. Controller commands update operating mode and schedule times.

# Configuration groups
- `devices`: RF command payloads, entities, initial state, and refresh intervals.
- `hass_retry`: timer that publishes the devices again until Home Assistant accepted them.
- `controller`: controlled app names, schedules, wind entities, hysteresis, and delays.
- `on_controller_update`: read wind inputs, calculate automatic requests, and publish controller attributes.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Three controllable pond devices and their wind controller.
using Dates
using .HA_Core
using .HA_Core.TimeUtil: hhmm_to_time, localtime_time
using .Device
import .HA_Core: app_config, app_names, initialize!, terminate!

"""
App that runs the pond devices and their wind controller.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppDevices <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level, the controller command entity (`commands.controller`) and the settings:
`devices` (name, entities, RF payloads, initial state and refresh timer of each device), `hass_retry` (timer that publishes the
devices until Home Assistant accepted them) and `controller` (timer, entity, controlled devices, day schedules in HHMM and the
wind thresholds with their wait and glitch times in seconds).
"""
app_config(::Type{AppDevices}) = AppConfig(
    log_file = "/applog/device.log",
    log_level = "INFO",
    commands = (; controller = "input_text.dev_controller_cmd"),
    settings = (; devices = (
        (; name = "dev_vijverpomp", entity = "binary_sensor.dev_vijver_pomp", command = "input_number.dev_vijver_pomp_cmd",
            init_out = false, init_mode = true, interval = 3600, offset = 3,
            rf_on = (device_id = "tristate_02a2aa_1", command = "ON"), rf_off = (device_id = "tristate_02a2aa_2", command = "ON")),
        (; name = "dev_vijverlamp", entity = "binary_sensor.dev_vijver_uvlamp", command = "input_number.dev_vijver_uvlamp_cmd",
            init_out = false, init_mode = true, interval = 3600, offset = 3,
            rf_on = (device_id = "tristate_02a8aa_1", command = "ON"), rf_off = (device_id = "tristate_02a8aa_2", command = "ON")),
        (; name = "dev_vijverlucht", entity = "binary_sensor.dev_vijver_lucht", command = "input_number.dev_vijver_lucht_cmd",
            init_out = false, init_mode = true, interval = 3600, offset = 3,
            rf_on = (device_id = "tristate_0a2a2a_1", command = "ON"), rf_off = (device_id = "tristate_0a2a2a_2", command = "ON")),
    ), hass_retry = (; offset = 1, interval = 5), controller = (
        interval = 180, offset = 1, entity = "sensor.dev_controller",
        pump = "dev_vijverpomp", uv = "dev_vijverlamp", air = "dev_vijverlucht",
        pump_start = 730, pump_end = 2200, air_start = 1, air_end = 730,
        pws_speed = (; entity = "sensor.pws_out_windspeed_mean", min = 12, max = 15, wait2on = 3600, wait2off = 300, glitch2on = 600, glitch2off = 180),
        pws_gust = (; entity = "sensor.pws_out_windgust_mean", min = 14, max = 17, wait2on = 3600, wait2off = 300, glitch2on = 600, glitch2off = 180),
        meteo_speed = (; entity = "sensor.ometeo_windspeed", min = 18, max = 20, wait2on = 3600, wait2off = 300, glitch2on = 600, glitch2off = 180),
        meteo_gust = (; entity = "sensor.ometeo_windgust", min = 30, max = 35, wait2on = 3600, wait2off = 300, glitch2on = 600, glitch2off = 180),
    )),
)

"Names of the four controller devices, shown in the health sensor."
app_names(::AppDevices) = ["dev_vijverpomp", "dev_vijverlamp", "dev_vijverlucht", "dev_controller"]

"""
Return the device `name` of the app.

# Arguments
- `app`: the app.
- `name`: device name from `settings.devices`.
"""
device_by_name(app, name) = context(app).state[:devices][name]::Union{DeviceRF,DeviceModbus}

"""
Build the devices and keep them in `ctx.state`, register a command and an update handler per device, the Home Assistant start
and retry handlers, and the controller command and timer.
"""
function initialize!(app::AppDevices)
    cfg = context(app).config.settings
    devices = Dict{String,Any}()
    for spec in cfg.devices
        devices[spec.name] = DeviceRF(spec.name, spec.entity, spec.command, spec.rf_on, spec.rf_off;
            init_out = spec.init_out, init_mode = spec.init_mode)
        add_handle!(app, "$(spec.name)_command", TrigState(spec.command), (a, data) -> on_device_command(a, spec.name, data))
        add_handle!(app, "$(spec.name)_update", TrigEvery(spec.offset, spec.interval), (a, _) -> on_device_update(a, spec.name))
    end
    context(app).state[:devices] = devices
    ccfg = cfg.controller
    pws_speed = ccfg.pws_speed
    threshold_pws_speed = StepStat.analog_threshold(; hyst_min = pws_speed.min, hyst_max = pws_speed.max, t_wait2on = pws_speed.wait2on,
        t_wait2off = pws_speed.wait2off, t_glitch2on = pws_speed.glitch2on, t_glitch2off = pws_speed.glitch2off, out_invert = true, out_init = false)
    pws_gust = ccfg.pws_gust
    threshold_pws_gust = StepStat.analog_threshold(; hyst_min = pws_gust.min, hyst_max = pws_gust.max, t_wait2on = pws_gust.wait2on,
        t_wait2off = pws_gust.wait2off, t_glitch2on = pws_gust.glitch2on, t_glitch2off = pws_gust.glitch2off, out_invert = true, out_init = false)
    meteo_speed = ccfg.meteo_speed
    threshold_meteo_speed = StepStat.analog_threshold(; hyst_min = meteo_speed.min, hyst_max = meteo_speed.max, t_wait2on = meteo_speed.wait2on,
        t_wait2off = meteo_speed.wait2off, t_glitch2on = meteo_speed.glitch2on, t_glitch2off = meteo_speed.glitch2off, out_invert = true, out_init = false)
    meteo_gust = ccfg.meteo_gust
    threshold_meteo_gust = StepStat.analog_threshold(; hyst_min = meteo_gust.min, hyst_max = meteo_gust.max, t_wait2on = meteo_gust.wait2on,
        t_wait2off = meteo_gust.wait2off, t_glitch2on = meteo_gust.glitch2on, t_glitch2off = meteo_gust.glitch2off, out_invert = true, out_init = false)
    context(app).state[:controller] = Dict{Symbol,Any}(
        :state => :auto, 
        :pump_auto => nothing, 
        :air_auto => nothing, 
        :threshold_pws_speed => threshold_pws_speed,
        :threshold_pws_gust => threshold_pws_gust, 
        :threshold_meteo_speed => threshold_meteo_speed, 
        :threshold_meteo_gust => threshold_meteo_gust
    )
    add_handle!(app, "hass_started", TrigEvent("plugin_started"), on_hass_started)
    add_handle!(app, "hass_retry", TrigEvery(cfg.hass_retry.offset, cfg.hass_retry.interval), on_hass_retry)
    add_handle!(app, "controller_command", TrigState(context(app).config.commands.controller), on_controller_command)
    add_handle!(app, "controller_update", TrigEvery(ccfg.offset, ccfg.interval), on_controller_update)
end

"Close the Modbus connections of the devices."
function terminate!(app::AppDevices)
    for device in values(get(context(app).state, :devices, Dict{String,Any}()))
        device isa DeviceModbus && Modbus.close!(device.connection)
    end
end

"""
Publish all devices and the controller once Home Assistant is up; a failure is logged and `on_hass_retry` tries again.

# Arguments
- `app`: the app.
- `_`: unused event payload.
"""
function on_hass_started(app, _)
    try
        for device in values(context(app).state[:devices])
            Device.publish!(device)
        end
        on_controller_update(app, nothing)
        context(app).state[:hass_published] = true
    catch error
        context(app).state[:hass_published] = false
        @warn("Device publication waiting for Home Assistant", reason = sprint(showerror, error))
    end
end

"Publish the devices again until the first publication succeeded."
function on_hass_retry(app, _)
    get(context(app).state, :hass_published, false) || on_hass_started(app, nothing)
end

"""
Publish the state of one device; a failure is logged.

# Arguments
- `app`: the app.
- `name`: device name.
"""
function on_device_update(app, name)
    try
        Device.publish!(device_by_name(app, name))
    catch error
        @warn("Device publication failed", device = name, reason = sprint(showerror, error))
    end
end

"""
Pass a command from the command entity of a device to the device.

# Arguments
- `app`: the app.
- `name`: device name.
- `data`: state change of the command entity, or the command itself.
"""
function on_device_command(app, name, data)
    command = get(data, "entity", nothing) == context(app).config.settings.devices[findfirst(x -> x.name == name, context(app).config.settings.devices)].command ? get(data, "new", nothing) : data
    Device.process_command!(device_by_name(app, name), command)
end

"Return whether `now_time` is in the range from `start_time` up to `end_time`; a range may cross midnight."
function _between(now_time, start_time, end_time)
    start_time <= end_time ? start_time <= now_time < end_time : now_time >= start_time || now_time < end_time
end

"""
Run one wind threshold on a sensor value. The threshold output is `true` while the wind is calm: it turns on after the value stayed at or
below `min` for the glitch time and off after it stayed at or above `max`. It starts `false`, so a restart waits for calm wind.

# Arguments
- `threshold`: threshold built in `initialize!`.
- `value`: current wind value.

# Returns
`true` while the wind is calm.
"""
function _wind_calm(threshold, value)
    state = StepBase.PipelineState(value; trig = "wind")
    threshold(state)
    return state.data::Bool
end

"Return the state of `entity` as a number, or `0.0` when it is missing or no number."
function _sensor_value(entity)
    value = Hass.entity_state(Hass.client(), entity)
    value === nothing && return 0.0
    try
        Float64(value.state)
    catch
        0.0
    end
end

"""
Apply a controller command: `state:off|manual|auto` or one of `pump_start`, `pump_end`, `air_start`, `air_end` with a HHMM value
(for example `pump_start:730`), then update the controller.

# Arguments
- `app`: the app.
- `data`: state change of the controller command entity.
"""
function on_controller_command(app, data)
    command = get(data, "new", nothing)
    command isa AbstractString && occursin(':', command) || return nothing
    name, raw = split(command, ':'; limit = 2)
    state = context(app).state[:controller]
    if name == "state"
        raw in ("off", "manual", "auto") || return nothing
        state[:state] = Symbol(raw)
    elseif name in ("pump_start", "pump_end", "air_start", "air_end")
        state[Symbol(name)] = parse(Int, raw)
    end
    on_controller_update(app, nothing)
end

"""
Evaluate the wind thresholds and the day schedules, switch the pump, UV lamp and air device automatically when the request changed,
and publish the controller state with its attributes.

# Arguments
- `app`: the app.
- `_`: unused timer payload.
"""
function on_controller_update(app, _)
    cfg = context(app).config.settings.controller
    runtime = context(app).state[:controller]
    calm = (
        pws_speed = _wind_calm(runtime[:threshold_pws_speed], _sensor_value(cfg.pws_speed.entity)),
        pws_gust = _wind_calm(runtime[:threshold_pws_gust], _sensor_value(cfg.pws_gust.entity)),
        meteo_speed = _wind_calm(runtime[:threshold_meteo_speed], _sensor_value(cfg.meteo_speed.entity)),
        meteo_gust = _wind_calm(runtime[:threshold_meteo_gust], _sensor_value(cfg.meteo_gust.entity)),
    )
    wind_ok = all(calm)
    current_time = localtime_time(context(app).store.local_time)
    pump_auto = runtime[:state] == :off ? false : runtime[:state] == :manual ? true : wind_ok && _between(current_time, hhmm_to_time(get(runtime, :pump_start, cfg.pump_start)), hhmm_to_time(get(runtime, :pump_end, cfg.pump_end)))
    air_auto = runtime[:state] == :off ? false : runtime[:state] == :manual ? true : wind_ok && _between(current_time, hhmm_to_time(get(runtime, :air_start, cfg.air_start)), hhmm_to_time(get(runtime, :air_end, cfg.air_end)))
    pump_auto != runtime[:pump_auto] && (runtime[:pump_auto] = pump_auto; Device.set_auto!(device_by_name(app, cfg.pump), pump_auto); Device.set_auto!(device_by_name(app, cfg.uv), pump_auto))
    air_auto != runtime[:air_auto] && (runtime[:air_auto] = air_auto; Device.set_auto!(device_by_name(app, cfg.air), air_auto))
    state_value = Dict(:off => 0, :manual => 1, :auto => 2)[runtime[:state]]
    pump_start = get(runtime, :pump_start, cfg.pump_start)
    pump_end = get(runtime, :pump_end, cfg.pump_end)
    air_start = get(runtime, :air_start, cfg.air_start)
    air_end = get(runtime, :air_end, cfg.air_end)
    attrs = Dict("pump_regime" => Int(_between(current_time, hhmm_to_time(pump_start), hhmm_to_time(pump_end))),
        "air_regime" => Int(_between(current_time, hhmm_to_time(air_start), hhmm_to_time(air_end))),
        "wind_ok" => Int(wind_ok), "pws_windspeed" => Int(calm.pws_speed), "pws_windgust" => Int(calm.pws_gust),
        "meteo_windspeed" => Int(calm.meteo_speed), "meteo_windgust" => Int(calm.meteo_gust),
        "pump_actief" => Int(pump_auto), "air_actief" => Int(air_auto),
        "pump_start" => pump_start, "pump_end" => pump_end, "air_start" => air_start, "air_end" => air_end)
    state = StepBase.PipelineState(Dict("state" => state_value, "attr" => attrs); trig = "controller")
    StepBase.section(state; log = true) do
        Hass.StepHass.set_sensor_attr(; id = cfg.entity, state)
    end
end
