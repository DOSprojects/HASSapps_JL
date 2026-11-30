"""Energy controller: settings and quarter-hour peak telemetry.

Loads the energy settings from their Home Assistant command entities, follows changes of those entities, and every minute
reads the sensors of the configured topology to update the quarter-hour peak predictions of the grid and the home and publish
them. The calculations live in the `Energy` module.

# Lifecycle
- `initialize!`: build the energy model, register the setting and quarter-peak handlers and load the current settings.
- `on_energy_setting`: apply a changed setting entity.
- `on_energy_quarter_peak`: calculate and publish the quarter-hour peaks.

# Helpers
- `_apply_setting`: apply one setting value and log it.
- `_energy_values`: read the sensor and formula values of the model.
- `_publish_quarter_peak`: write the sensors of one quarter-hour peak.
"""

using .HA_Core
using .Hass
using .Energy
import .HA_Core: app_config, initialize!

"""
App that controls the energy settings and publishes the quarter-hour peaks.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppEnergyController <: AbstractApp
    ctx::AppContext
end

"Energy topology: per kind of device (grid, inverter, solar, battery, home) the devices, their data source entities and their quarter-hour peak sensors."
const _ENERGY_TOPOLOGY = Dict{String,Any}(
    "grid" => Dict("grid" => Dict(
        "datasource" => Dict("power_in" => "sensor.dsmr_power_cons", "power_out" => "sensor.dsmr_power_prod", "energy_in" => "sensor.dsmr_elek_cons", "energy_out" => "sensor.dsmr_elek_prod", "tariff" => "sensor.dsmr_elek_sw_tariff"),
        "qpeak" => Dict("tstamp" => "sensor.dsmr_tstamp", "energy" => "energy_in", "power" => "power_in", "predict" => "sensor.ems_quart_grid_predict", "predict_prev" => "sensor.ems_quart_grid_predict_prev", "run" => "sensor.ems_quart_grid_run"))),
    "inverter" => Dict("solis" => Dict(
        "datasource" => Dict("power_out" => "sensor.solis_power_out", "power_in" => "sensor.solis_power_in"))),
    "solar" => Dict("pv_achter" => Dict("datasource" => Dict("power_out" => "sensor.pv1_power")), "pv_zij" => Dict("datasource" => Dict("power_out" => "sensor.pv2_power"))),
    "battery" => Dict("battery_1" => Dict("datasource" => Dict("power_in_out" => "sensor.dsmr_power_bat_1", "cap_pct" => "sensor.battery_soc_1")), "battery_2" => Dict("datasource" => Dict("power_in_out" => "sensor.dsmr_power_bat_2", "cap_pct" => "sensor.battery_soc_2"))),
    "home" => Dict(
        "total" => Dict("datasource" => Dict("power_in_out" => "sensor.solis_home_power", "energy_in" => "sensor.solis_home_energy_d"), "qpeak" => Dict("tstamp" => "time", "energy" => "energy_in", "power" => "power_in_out", "predict" => "sensor.ems_quart_home_predict", "predict_prev" => "sensor.ems_quart_home_predict_prev", "run" => "sensor.ems_quart_home_run")),
        "car" => Dict("datasource" => Dict("power_out" => "sensor.ev_charger_power", "active" => "binary_sensor.ev_connected")),
        "washer" => Dict("datasource" => Dict("power_out" => "sensor.washer_power", "active" => "binary_sensor.washer_running"))),
)

"""
Static configuration of the app: log file and level, the balance state entity (`commands.balance_state`) and the settings:
the energy `topology` and the quarter-peak timer (`interval` and `offset` in seconds).
"""
app_config(::Type{AppEnergyController}) = AppConfig(
    log_file = "/applog/energy_controller.log",
    log_level = "INFO",
    commands = (; balance_state = "sensor.ems_balance_state"),
    settings = (; topology = _ENERGY_TOPOLOGY, interval = 60, offset = 1),
)

"Build the energy model, register a handler per setting entity and the quarter-peak timer, and apply the current settings."
function initialize!(app::AppEnergyController)
    ctx = context(app)
    ctx.state[:settings] = Settings()
    ctx.state[:model] = EnergyModel(ctx.config.settings.topology)
    ctx.state[:telemetry] = Dict{String,Any}()
    for command in COMMANDS
        add_handle!(app, "setting_$(command.key)", TrigState(command.entity_id), on_energy_setting)
    end
    add_handle!(app, "quarter_peak", TrigEvery(ctx.config.settings.offset, ctx.config.settings.interval), on_energy_quarter_peak)
    for command in COMMANDS
        state = Hass.entity_state(Hass.client(), command.entity_id)
        state === nothing || _apply_setting(app, command.key, state.state)
    end
end

"""
Apply the raw value of one setting; an invalid value is logged and ignored.

# Arguments
- `app`: the app.
- `key`: name of the setting.
- `raw`: value of the command entity.
"""
function _apply_setting(app, key, raw)
    try
        apply!(context(app).state[:settings], key, raw)
        @info "Energy setting updated" key value = getproperty(context(app).state[:settings], Symbol(key))
    catch error
        @warn "Invalid energy setting ignored" key raw reason = sprint(showerror, error)
    end
end

"""
Apply the new value of a setting entity.

# Arguments
- `app`: the app.
- `data`: state change with the `"entity"` and its `"new"` state.
"""
function on_energy_setting(app, data)
    command = command_for_entity(get(data, "entity", ""))
    command === nothing || _apply_setting(app, command.key, get(data, "new", nothing))
end

"""
Read the sensors of the model and evaluate its formulas.

# Arguments
- `app`: the app.
- `model`: the `EnergyModel`.

# Returns
A dictionary with the value of every sensor and formula that has one.
"""
function _energy_values(app, model)
    client = Hass.client()
    read = entity -> read_number(client, entity)
    values = snapshot(model.sensors, model.formulas, read)
    resolved = Dict{String,Float64}()
    for key in keys(model.sensors)
        value = get(values, key, nothing)
        value === nothing || (resolved[key] = value)
    end
    for key in keys(model.formulas)
        value = get(values, key, nothing)
        value === nothing || (resolved[key] = value)
    end
    return resolved
end

"""
Read the model values, keep the telemetry in the state and update and publish every quarter-hour peak that has a new reading.

# Arguments
- `app`: the app.
- `_`: unused timer payload.
"""
function on_energy_quarter_peak(app, _)
    model = context(app).state[:model]::EnergyModel
    values = _energy_values(app, model)
    context(app).state[:telemetry] = telemetry(model, values)
    now = floor(Int, time())
    for (device_id, peak) in model.peaks
        update!(peak, now, values) || continue
        _publish_quarter_peak(app, device_id, peak)
    end
end

"""
Publish the mean power, the running energy and the prediction of one quarter-hour peak.

# Arguments
- `app`: the app.
- `device_id`: name of the device the peak belongs to.
- `peak`: the quarter-hour peak state.
"""
function _publish_quarter_peak(app, device_id, peak)
    state = StepBase.PipelineState(nothing; trig = "quarter_peak_$(device_id)")
    outputs = (
        ("sensor.ems_quart_$(device_id)_pwr_mean", round(peak.power_mean, digits = 2), Dict{String,Any}()),
        (
            peak.out_run,
            round(peak.energy_run, digits = 2),
            Dict("idx" => peak.idx, "ac" => round.(peak.power_history_mean, digits = 2), "ap" => round.(peak.power_history_pred, digits = 2)),
        ),
        (
            peak.out_predict,
            round(peak.power_pred_pwr, digits = 2),
            Dict("l" => round(peak.power_pred_lin, digits = 2), "a" => round(peak.power_pred_alt, digits = 2)),
        ),
        (
            peak.out_predict_prev,
            round(peak.power_prev_pred_pwr, digits = 2),
            Dict("l" => round(peak.power_prev_pred_lin, digits = 2), "a" => round(peak.power_prev_pred_alt, digits = 2)),
        ),
    )
    for (id, value, attr) in outputs
        StepBase.section(state; log = true) do
            state.data = Dict{String,Any}("state" => value, "attr" => attr)
            Hass.StepHass.set_sensor_attr(; id, state)
        end
    end
end