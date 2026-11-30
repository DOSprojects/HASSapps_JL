using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

"""Enovates EV charger Modbus app.

Owns one lazy `Modbus.Connection`, polls charger register blocks, decodes values through the `Step*` modules, publishes telemetry and
queues setpoint writes from the command helper. Device connection settings and command entities
are defined in `app_config`; `terminate!` closes the connection and removes no shared module state.

# Main helpers
- `on_command`: convert current or power commands into register-400 milliamps.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Enovates app: reads the Enovates EV charger over Modbus TCP and publishes the readings to Home Assistant.
#
# Every few minutes the app reads the register ranges of the charger with the `Modbus` module and writes the values to the
# `sensor.enovates_*` entities, which must exist in Home Assistant (the AppDaemon packager creates them). The state of the
# connection is reported by the link health (`modbus:host:port`), not by sensors.
#
# The charger current is set with a command in the input text `input_text.enovates_cmd`, written as `command:value`:
# - `set_c_cur:16` sets the charging current to 16 A.
# - `set_c_pwr:3.7` sets the charging power to 3.7 kW (at 230 V).
# The write goes to register 400 in mA and the setpoint sensors are read again at once.
#
# Device and Home Assistant settings live in `app_config(::Type{AppEnovates})` below.
using .HA_Core
using .HA_Core.TimeUtil
import .HA_Core: app_config, initialize!, terminate!, app_counters

# =============================================================================
# CONFIGURATION
# =============================================================================

"Register that holds the current setpoint in mA."
const ENOVATES_SETPOINT_REG = 400

"Voltage of one charger phase in V, used to convert between current and power."
const ENOVATES_VOLTAGE = 230

# =============================================================================
# APP
# =============================================================================

"""
App that reads the Enovates charger.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppEnovates <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level, the command entity, and the settings: the `modbus` connection (host,
port, device id, `timeout` in s, `retries` and `retry_delay` per request, `fail_after`, `retry`, `retry_max` and `retry_stable`
for a link that is down, `reconnect_each_request`) and the `polls` timers (`offset` and `interval` in s per register block).
"""
app_config(::Type{AppEnovates}) = AppConfig(
    monitor_prefix = "enovates",
    log_file = "/applog/enovates.log",
    log_level = "INFO",
    commands = (; command_entity = "input_text.enovates_cmd"),
    settings = (;
        # timeout in s, extra attempts per request, pause between attempts in s; link down after fail_after failed rounds in a row,
        # then wait retry s (doubles per round, at most retry_max) and start again at retry after retry_stable s of good service;
        # reconnect_each_request opens a fresh connection per request and never waits.
        modbus = (;
            host = "192.168.0.145",
            port = 502,
            device_id = 1,
            timeout = 2,
            retries = 2,
            retry_delay = 0.25,
            fail_after = 1,
            retry = 10,
            retry_max = 120,
            retry_stable = 30,
            reconnect_each_request = true,
        ),
        polls = (;
            version = (; offset = 1, interval = 14600),
            state = (; offset = 2, interval = 240),
            power = (; offset = 2, interval = 240),
            mode3 = (; offset = 2, interval = 240),
            current_set = (; offset = 2, interval = 240),
        ),
    ),
)

"Create the Modbus connection and register the command handler and one timer per register block."
function initialize!(app::AppEnovates)
    cfg = context(app).config.settings.modbus
    isempty(cfg.host) && error("Enovates needs a host in AppConfig.settings.modbus")
    context(app).state[:modbus] = Modbus.Connection(
        cfg.host,
        cfg.port;
        device_id = cfg.device_id,
        timeout = cfg.timeout,
        retries = cfg.retries,
        retry_delay = cfg.retry_delay,
        fail_after = cfg.fail_after,
        reconnect_each_request = cfg.reconnect_each_request,
        retry = cfg.retry,
        retry_max = cfg.retry_max,
        retry_stable = cfg.retry_stable,
    )
    polls = context(app).config.settings.polls
    add_handle!(app, "command", TrigState(context(app).config.commands.command_entity), on_command)
    add_handle!(app, "version", TrigEvery(polls.version.offset, polls.version.interval), on_version)
    add_handle!(app, "state", TrigEvery(polls.state.offset, polls.state.interval), on_state)
    add_handle!(app, "power", TrigEvery(polls.power.offset, polls.power.interval), on_power)
    add_handle!(app, "mode3", TrigEvery(polls.mode3.offset, polls.mode3.interval), on_mode3)
    add_handle!(app, "current_set", TrigEvery(polls.current_set.offset, polls.current_set.interval), on_current_set)
end

"Close the Modbus connection."
function terminate!(app::AppEnovates)
    conn = get(context(app).state, :modbus, nothing)
    conn === nothing || Modbus.close!(conn)
end

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

"Return the Modbus connection of the app."
_enovates_conn(app) = context(app).state[:modbus]::Modbus.Connection

"Return the retry and reconnect counters of the connection for the health sensor."
function app_counters(app::AppEnovates)
    conn = get(context(app).state, :modbus, nothing)
    return conn === nothing ? (; retry = 0, reconn = 0) : Modbus.counters(conn)
end

"Poll registers `first` to `last` into the buffer of `state`; a failed poll is logged as a stop of the run and returns `false`."
function _enovates_poll!(state, conn, first::Integer, last::Integer)
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 3, first, last, state)
    end
    return state.stop == StepBase.OK
end

# -----------------------------------------------------------------------------
# Handlers
# -----------------------------------------------------------------------------

"Poll the firmware version (registers 0 to 1)."
function on_version(app, data)
    conn = _enovates_conn(app)
    state = StepBase.PipelineState(nothing; trig = "enovates_version")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 3, first = 0, last = 1, state)
        StepBuffer.read_uint32(; state)
        raw = state.data
        state.data = round((raw >> 16) + (raw & 0xffff) / 100; digits = 2)
        Hass.StepHass.set_sensor(; id = "sensor.enovates_version", state)
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"Poll the OCPP, load shedding, load, contactor and LED states (registers 52 to 56)."
function on_state(app, data)
    conn = _enovates_conn(app)
    state = StepBase.PipelineState(nothing; trig = "enovates_state")
    if _enovates_poll!(state, conn, 52, 56)
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_occp_state", state)
        end
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_load_shedding", state)
        end
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_load_state", state)
        end
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_cont_state", state)
        end
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_led_idx", state)
        end
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"Poll the current, voltage, power, wallbox current and total energy (registers 200 to 217)."
function on_power(app, data)
    conn = _enovates_conn(app)
    state = StepBase.PipelineState(nothing; trig = "enovates_power")
    if _enovates_poll!(state, conn, 200, 217)
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16_scale(; state, scale = 0.001, digits = 3)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_current", state)
        end
        StepBase.section(state; log = true) do
            state.bufferpos += 4
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_voltage", state)
        end
        StepBase.section(state; log = true) do
            state.bufferpos += 4
            StepBuffer.read_sint16_scale(; state, scale = 0.001, digits = 3)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_power", state)
        end
        StepBase.section(state; log = true) do
            state.bufferpos += 4
            StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_wallbox_current", state)
        end
        StepBase.section(state; log = true) do
            state.bufferpos += 8
            StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_e_total", state)
        end
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"Poll the mode 3 state (registers 300 to 307)."
function on_mode3(app, data)
    conn = _enovates_conn(app)
    state = StepBase.PipelineState(nothing; trig = "enovates_mode3")
    if _enovates_poll!(state, conn, 300, 307)
        StepBase.section(state; log = true) do
            StepBuffer.read_sint16(; state)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_mode3_state", state)
        end
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"Poll the current setpoint and show it as current and power."
function on_current_set(app, data)
    conn = _enovates_conn(app)
    state = StepBase.PipelineState(nothing; trig = "enovates_current_set")
    if _enovates_poll!(state, conn, ENOVATES_SETPOINT_REG, ENOVATES_SETPOINT_REG)
        StepBase.section(state; log = true) do
            StepBuffer.read_uint16_scale(; state, scale = 0.001, digits = 3)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_current_set", state)
            StepConversion.float_scale(; state, value = state.data, scale = ENOVATES_VOLTAGE / 1000, digits = 3)
            Hass.StepHass.set_sensor(; id = "sensor.enovates_power_set", state)
        end
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"""
Write the setpoint for a command `name:value` (`set_c_cur:16` in A or `set_c_pwr:3.7` in kW) in mA and read the setpoint sensors
again; unknown names, values that are no number and values out of range are logged or ignored.

# Arguments
- `app`: the app.
- `data`: state change of the command entity.
"""
function on_command(app, data)
    command = get(data, "new", nothing)
    command isa AbstractString && occursin(':', command) || return nothing
    name, text = split(command, ':'; limit = 2)
    value = tryparse(Float64, strip(text))
    if value === nothing
        @error("Enovates command $command: value is no number")
        return nothing
    end
    milliamps = if name == "set_c_pwr"
        floor(Int, value * 1_000_000 / ENOVATES_VOLTAGE)
    elseif name == "set_c_cur"
        trunc(Int, value * 1000)
    else
        return nothing
    end
    if !(0 <= milliamps <= typemax(UInt16))
        @error("Enovates command $command: $milliamps mA is out of range")
        return nothing
    end
    @info("Enovates $name: write $text = $milliamps mA")
    conn = _enovates_conn(app)
    state = StepBase.PipelineState(milliamps; trig = "enovates_command")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.write_data(; conn, fc = 6, addr = ENOVATES_SETPOINT_REG, state)
    end
    on_current_set(app, Dict{String,Any}())
    return nothing
end
