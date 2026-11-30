"""
Energy measurements used by the energy controller app.

This library contains the active migration slice from the former AppDaemon app:
runtime settings, command-helper mapping, lazy metric snapshots, topology
telemetry, and quarter-hour peak prediction. Device control and balance strategy
are intentionally outside this module until the Julia device command contract is
implemented.
"""
module Energy

using Dates

export BalanceMode, BalancePolicy, Settings, Command, COMMANDS, command_for_entity,
    QuarterPeak, EnergyModel, snapshot, telemetry, summary, read_number, apply!, update!

"""
How the balance controller distributes energy: nothing, only solar, a night tariff boost, or one of three quarter-hour peak targets
(the largest default, a target and a preset).
"""
@enum BalanceMode manual_idle=1 only_solar night_tariff_boost quarter_peak_max_default quarter_peak_target quarter_peak_preset

"Priority of the balance controller: safety against peaks first, the tariff first or solar first."
@enum BalancePolicy safety_peak_first=1 tariff_first solar_first

"""
Runtime settings of the energy controller, changed through the command entities.

# Fields
- `enabled::Bool`: the balance controller is on.
- `hold::Bool`: keep the current state.
- `mode::BalanceMode`: how energy is distributed.
- `policy::BalancePolicy`: what has priority.
- `peak_preset::Float64`: preset of the quarter-hour peak in kW.
"""
mutable struct Settings
    enabled::Bool
    hold::Bool
    mode::BalanceMode
    policy::BalancePolicy
    peak_preset::Float64
end

"Settings at the start: enabled, not on hold, `manual_idle`, `safety_peak_first` and a preset of 2.5 kW."
Settings() = Settings(true, false, manual_idle, safety_peak_first, 2.5)

"Return the `BalanceMode` or `BalancePolicy` named `raw`; an unknown name throws an `ArgumentError`."
function _enum_value(::Type{BalanceMode}, raw)
    key = Symbol(lowercase(strip(string(raw))))
    values = Dict(:manual_idle => manual_idle, :only_solar => only_solar, :night_tariff_boost => night_tariff_boost,
        :quarter_peak_max_default => quarter_peak_max_default, :quarter_peak_target => quarter_peak_target, :quarter_peak_preset => quarter_peak_preset)
    haskey(values, key) || throw(ArgumentError("Unknown mode: $raw"))
    return values[key]
end

function _enum_value(::Type{BalancePolicy}, raw)
    key = Symbol(lowercase(strip(string(raw))))
    values = Dict(:safety_peak_first => safety_peak_first, :tariff_first => tariff_first, :solar_first => solar_first)
    haskey(values, key) || throw(ArgumentError("Unknown policy: $raw"))
    return values[key]
end

"""
Set one setting from the raw text of its command entity.

# Arguments
- `settings::Settings`: settings to change.
- `key::AbstractString`: `"enabled"`, `"hold"`, `"mode"`, `"policy"` or `"peak_preset"`.
- `raw`: value of the entity; an invalid value throws an `ArgumentError`.
"""
function apply!(settings::Settings, key::AbstractString, raw)
    key in ("enabled", "hold", "mode", "policy", "peak_preset") || throw(ArgumentError("Unknown setting: $key"))
    text = lowercase(strip(string(raw)))
    if key == "enabled" || key == "hold"
        text in ("on", "off", "true", "false") || throw(ArgumentError("Not a boolean: $raw"))
        setproperty!(settings, Symbol(key), text in ("on", "true"))
    elseif key == "mode"
        settings.mode = _enum_value(BalanceMode, raw)
    elseif key == "policy"
        settings.policy = _enum_value(BalancePolicy, raw)
    else
        settings.peak_preset = max(0.0, parse(Float64, text))
    end
    return settings
end

"""
Command entity of one setting.

# Fields
- `key::String`: name of the setting.
- `entity_id::String`: Home Assistant entity that holds the setting.
- `attributes::Dict{String,Any}`: icon, options and initial value of the entity.
"""
struct Command
    key::String
    entity_id::String
    attributes::Dict{String,Any}
end

"Command entities of all settings."
const COMMANDS = [
    Command("enabled", "input_boolean.energy_ms_balance_enabled", Dict("icon" => "mdi:toggle-switch", "initial" => true)),
    Command("hold", "input_boolean.energy_ms_balance_hold", Dict("icon" => "mdi:pause-circle", "initial" => false)),
    Command("mode", "input_select.energy_ms_balance_mode", Dict("icon" => "mdi:shape-outline", "options" => ["manual_idle", "only_solar", "night_tariff_boost", "quarter_peak_max_default", "quarter_peak_target", "quarter_peak_preset"], "initial" => "manual_idle")),
    Command("policy", "input_select.energy_ms_balance_policy", Dict("icon" => "mdi:sort", "options" => ["safety_peak_first", "tariff_first", "solar_first"], "initial" => "safety_peak_first")),
    Command("peak_preset", "input_number.energy_ms_peak_preset_kw", Dict("icon" => "mdi:gauge", "min" => 0, "max" => 10, "step" => 0.1, "initial" => 2.5, "unit_of_measurement" => "kW")),
]

"Return the command of a setting entity, or `nothing` when the entity is none."
function command_for_entity(entity)
    index = findfirst(command -> command.entity_id == entity, COMMANDS)
    return index === nothing ? nothing : COMMANDS[index]
end

"Length of a quarter hour in seconds."
const QUARTER_S = 900

"Length of one slot of the power history in seconds."
const SLOT_S = 30

"Number of slots in the power history of a quarter hour."
const SLOTS = 30

"""
Running state of the quarter-hour peak of one device: the energy and power so far and three predictions of the mean power at the end.

# Fields
- `inp_power::String`: key of the power value.
- `inp_energy::String`: key of the energy value.
- `inp_tstamp::String`: key of the time of the energy reading, or `"time"` for the local clock.
- `out_run::String`: sensor with the running energy.
- `out_predict::String`: sensor with the prediction.
- `out_predict_prev::String`: sensor with the prediction at the end of the previous quarter.
- `idx::Int`: last filled slot of the power history.
- `quarter_start::Int`: start of the current quarter as Unix time.
- `duration_left::Int`: seconds left in the quarter.
- `sensor_start::Int`: time of the first energy reading of the quarter.
- `energy_start::Float64`: energy at the first reading of the quarter.
- `energy_run::Float64`: energy since the start of the quarter.
- `energy_prev_run::Float64`: energy of the previous quarter.
- `power_mean::Float64`: mean power since the start of the quarter.
- `power_pred_lin::Float64`: predicted mean power at the end, from the mean power so far.
- `power_pred_pwr::Float64`: predicted mean power at the end, from the current power.
- `power_pred_alt::Float64`: predicted mean power at the end, from the larger of both.
- `power_prev_pred_lin::Float64`, `power_prev_pred_pwr::Float64`, `power_prev_pred_alt::Float64`: the predictions of the previous quarter.
- `power_history_mean::Vector{Float64}`: mean power per slot.
- `power_history_pred::Vector{Float64}`: prediction per slot.
"""
mutable struct QuarterPeak
    inp_power::String
    inp_energy::String
    inp_tstamp::String
    out_run::String
    out_predict::String
    out_predict_prev::String
    idx::Int
    quarter_start::Int
    duration_left::Int
    sensor_start::Int
    energy_start::Float64
    energy_run::Float64
    energy_prev_run::Float64
    power_mean::Float64
    power_pred_lin::Float64
    power_pred_pwr::Float64
    power_pred_alt::Float64
    power_prev_pred_lin::Float64
    power_prev_pred_pwr::Float64
    power_prev_pred_alt::Float64
    power_history_mean::Vector{Float64}
    power_history_pred::Vector{Float64}
end

"Create the state of a quarter-hour peak from its input keys and its three output sensors."
QuarterPeak(power, energy, tstamp, run, predict, predict_prev) = QuarterPeak(
    power, energy, tstamp, run, predict, predict_prev, 0, 0, 0, 0, 0.0, 0.0, 0.0,
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, zeros(SLOTS), zeros(SLOTS))

"""
Update the peak with the readings at time `now`: start a new quarter when it began, otherwise calculate the running energy, the mean
power, the predictions and the power history.

# Arguments
- `peak::QuarterPeak`: state to update.
- `now::Int`: Unix time in seconds.
- `values`: sensor values by key.

# Returns
`true` when the peak has new values to publish.
"""
function update!(peak::QuarterPeak, now::Int, values)
    haskey(values, peak.inp_energy) || return false
    sample_ts = peak.inp_tstamp == "time" ? now : get(values, peak.inp_tstamp, nothing)
    sample_ts === nothing && return false
    energy = Float64(values[peak.inp_energy])
    power = Float64(get(values, peak.inp_power, 0.0))
    start = fld(now, QUARTER_S) * QUARTER_S
    into = now - start
    peak.duration_left = QUARTER_S - into
    new_quarter = peak.quarter_start != start
    if new_quarter
        peak.energy_prev_run = peak.energy_run
        peak.power_prev_pred_lin = peak.power_pred_lin
        peak.power_prev_pred_pwr = peak.power_pred_pwr
        peak.power_prev_pred_alt = peak.power_pred_alt
        peak.quarter_start = start
        fill!(peak.power_history_mean, 0.0)
        fill!(peak.power_history_pred, 0.0)
        peak.idx = 0
    end
    if new_quarter || energy < peak.energy_start
        peak.energy_start = energy
        peak.sensor_start = Int(sample_ts)
        peak.energy_run = 0.0
        peak.power_mean = 0.0
        peak.power_pred_lin = 0.0
        peak.power_pred_pwr = 0.0
        peak.power_pred_alt = 0.0
        return true
    end
    elapsed = Int(sample_ts) - peak.sensor_start
    peak.energy_run = energy - peak.energy_start
    peak.power_mean = elapsed > 0 ? peak.energy_run * 3600.0 / elapsed : 0.0
    left_h = peak.duration_left / 3600.0
    peak.power_pred_lin = round((peak.energy_run + peak.power_mean * left_h) / 0.25, digits=3)
    peak.power_pred_pwr = round((peak.energy_run + power * left_h) / 0.25, digits=3)
    peak.power_pred_alt = round((peak.energy_run + max(power, peak.power_mean) * left_h) / 0.25, digits=3)
    index = min(SLOTS - 1, fld(into, SLOT_S))
    if index > peak.idx + 1
        peak.power_history_mean[peak.idx + 2:index] .= peak.power_history_mean[peak.idx + 1]
        peak.power_history_pred[peak.idx + 2:index] .= peak.power_history_pred[peak.idx + 1]
    end
    peak.power_history_mean[index + 1] = peak.power_mean
    peak.power_history_pred[index + 1] = peak.power_pred_pwr
    peak.idx = index
    return true
end

"""
Lazy values of the sensors and formulas of the model: a value is read or calculated on first use and cached.

# Fields
- `sensors::Dict{String,String}`: entity of each sensor key.
- `formulas::Dict{String,String}`: formula of each calculated key, using `+ - * /`, numbers and other keys.
- `read::Function`: function that reads the value of an entity.
- `cache::Dict{String,Union{Float64,Nothing}}`: values found so far.
"""
mutable struct MetricSnapshot
    sensors::Dict{String,String}
    formulas::Dict{String,String}
    read::Function
    cache::Dict{String,Union{Float64,Nothing}}
end

"Calculate a formula; an unsupported expression throws an `ArgumentError`."
function _formula(model::MetricSnapshot, expression::String, stack)
    parsed = Meta.parse(expression)
    function evaluate(node)
        node isa Number && return Float64(node)
        node isa Symbol && return _resolve(model, String(node), stack)
        if !(node isa Expr && node.head == :call && length(node.args) == 3 && string(node.args[1]) in ("+", "-", "*", "/"))
            throw(ArgumentError("Unsupported formula: $expression"))
        end
        left, right = evaluate(node.args[2]), evaluate(node.args[3])
        string(node.args[1]) == "+" && return left + right
        string(node.args[1]) == "-" && return left - right
        string(node.args[1]) == "*" && return left * right
        return left / right
    end
    evaluate(parsed)
end

"Return the value of `key`: cached, calculated from its formula or read from its sensor; a circular formula throws an `ArgumentError`."
function _resolve(model::MetricSnapshot, key, stack)
    haskey(model.cache, key) && return model.cache[key]
    key in stack && throw(ArgumentError("Circular formula at $key"))
    value = if haskey(model.formulas, key)
        _formula(model, model.formulas[key], [stack; key])
    elseif haskey(model.sensors, key)
        model.read(model.sensors[key])
    else
        nothing
    end
    model.cache[key] = value
    return value
end

"Return the value of `key`, or `default` when it has none."
function Base.get(model::MetricSnapshot, key, default)
    value = _resolve(model, key, String[])
    return value === nothing ? default : value
end
"Return whether `key` has a value."
Base.haskey(model::MetricSnapshot, key) = _resolve(model, key, String[]) !== nothing

"Create the lazy values of the given sensors and formulas, read through `read(entity)`."
snapshot(sensors, formulas, read) = MetricSnapshot(sensors, formulas, read, Dict{String,Union{Float64,Nothing}}())

"""
Sensors, formulas and quarter-hour peaks of the topology.

# Fields
- `sensors::Dict{String,String}`: entity of each sensor key.
- `formulas::Dict{String,String}`: formula of each calculated key.
- `peaks::Dict{String,QuarterPeak}`: quarter-hour peak per device.
- `devices::Dict{String,Dict{String,Any}}`: kind and data keys per device.
"""
mutable struct EnergyModel
    sensors::Dict{String,String}
    formulas::Dict{String,String}
    peaks::Dict{String,QuarterPeak}
    devices::Dict{String,Dict{String,Any}}
end

"Register a datasource of a device as sensor or, when it starts with `=`, as formula; returns its key."
function _register!(model, owner, name, value)
    key = "$(owner)_I_$(name)"
    text = strip(string(value))
    if startswith(text, "=")
        model.formulas[key] = replace(strip(text[2:end]), r"\b([A-Za-z_]\w*)\.([A-Za-z_]\w*)\b" => s"\1_I_\2")
    else
        model.sensors[key] = text
    end
    key
end

"Build the model from the topology: the devices with their datasources and the quarter-hour peaks."
function EnergyModel(topology::AbstractDict)
    model = EnergyModel(Dict{String,String}(), Dict{String,String}(), Dict{String,QuarterPeak}(), Dict{String,Dict{String,Any}}())
    for (kind, nodes) in topology
        nodes isa AbstractDict || continue
        for (owner, raw) in nodes
            config = Dict{String,Any}(string(k) => v for (k, v) in pairs(raw))
            data = Dict{String,String}()
            for (name, value) in pairs(get(config, "datasource", Dict()))
                data[string(name)] = _register!(model, owner, name, value)
            end
            model.devices[string(owner)] = Dict("kind" => string(kind), "data" => data)
            qpeak = get(config, "qpeak", nothing)
            qpeak isa AbstractDict || continue
            power = get(qpeak, "power", get(data, "power_in", ""))
            energy = get(qpeak, "energy", get(data, "energy_in", ""))
            tstamp = get(qpeak, "tstamp", "time")
            power_key = haskey(data, string(power)) ? data[string(power)] : _register!(model, owner, "qpeak_power", power)
            energy_key = haskey(data, string(energy)) ? data[string(energy)] : _register!(model, owner, "qpeak_energy", energy)
            time_key = tstamp == "time" ? "time" : _register!(model, owner, "qpeak_tstamp", tstamp)
            peak_id = string(owner) == "total" ? "home" : string(owner)
            model.peaks[peak_id] = QuarterPeak(power_key, energy_key, time_key, string(get(qpeak, "run", "")), string(get(qpeak, "predict", "")), string(get(qpeak, "predict_prev", "")))
        end
    end
    model
end

"Return the values per device and name that are available in `values`."
function telemetry(model::EnergyModel, values)
    result = Dict{String,Dict{String,Float64}}()
    for (device, config) in model.devices
        data = config["data"]
        reading = Dict{String,Float64}()
        for (name, key) in data
            haskey(values, key) || continue
            reading[name] = values[key]
        end
        isempty(reading) || (result[device] = reading)
    end
    result
end

"Return the values per device and name, `0.0` for a missing value."
summary(model::EnergyModel, values) = Dict(device => Dict(name => get(values, key, 0.0) for (name, key) in config["data"]) for (device, config) in model.devices)

"""
Read an entity as number: `on` is 1, `off` is 0 and a date-time is its Unix time.

# Arguments
- `client`: Home Assistant client.
- `entity`: entity ID.

# Returns
The number, or `nothing` when the entity is missing or no number.
"""
function read_number(client, entity)
    state = Main.Hass.entity_state(client, entity)
    state === nothing && return nothing
    raw = state.state
    raw == "on" && return 1.0
    raw == "off" && return 0.0
    try
        return parse(Float64, raw)
    catch
        try
            return Dates.datetime2unix(DateTime(raw))
        catch
            return nothing
        end
    end
end

end