using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

"""Solis hybrid-inverter Modbus app.

Owns one lazy `Modbus.Connection`, polls inverter, PV, battery, grid, energy, and schedule register blocks, decodes
telemetry into Home Assistant sensors and binary sensors, and handles configured control writes. Connection settings and
the command entity are held in `AppConfig`.

# Poll groups
- `on_solis_energy_status`: PV totals, inverter status, temperature, frequency, and faults.
- `on_solis_pv_ac`: PV strings and inverter AC power values.
- `on_solis_battery_energy`: battery, home, backup, grid, and energy totals.
- `on_solis_grid` and `on_solis_schedule`: grid telemetry and charge schedule state.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Solis Hybrid inverter app over Modbus TCP.
using .HA_Core
using .HA_Core.TimeUtil
import .HA_Core: app_config, initialize!, terminate!, app_counters

"""
App that polls the Solis inverter.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppSolis <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level, the command entity, and the settings: the `modbus` connection (host,
port, device id, `timeout` in s, `retries` and `retry_delay` per request, `fail_after`, `retry`, `retry_max` and `retry_stable`
for a link that is down) and the `polls` timers (`offset` and `interval` in s per register block).
"""
app_config(::Type{AppSolis}) = AppConfig(
    monitor_prefix = "solis",
    log_file = "/applog/solis.log",
    log_level = "INFO",
    commands = (; command_entity = "input_text.solis_cmd"),
    # timeout in s, extra attempts per request, pause between attempts in s; link down after fail_after failed rounds in a row,
    # then wait retry s (doubles per round, at most retry_max) and start again at retry after retry_stable s of good service.
    settings = (;
        modbus = (;
            host = "192.168.0.198",
            port = 8899,
            device_id = 1,
            timeout = 2,
            retries = 2,
            retry_delay = 0.5,
            fail_after = 2,
            retry = 10,
            retry_max = 120,
            retry_stable = 60,
        ),
        polls = (;
            energy_status = (; offset = 2, interval = 121),
            pv_ac = (; offset = 4, interval = 31),
            battery_energy = (; offset = 1, interval = 32),
            grid = (; offset = 3, interval = 20),
            schedule = (; offset = 6, interval = 120),
        ),
    ),
)

"Return the Modbus connection of the app."
solis_conn(app) = context(app).state[:modbus]::Modbus.Connection

"Return the retry and reconnect counters of the connection for the health sensor."
function app_counters(app::AppSolis)
    conn = get(context(app).state, :modbus, nothing)
    return conn === nothing ? (; retry = 0, reconn = 0) : Modbus.counters(conn)
end

"Create the Modbus connection and register the command handler and one timer per register block."
function initialize!(app::AppSolis)
    cfg = context(app).config.settings.modbus
    isempty(cfg.host) && error("Solis needs a host in AppConfig.settings.modbus")
    context(app).state[:modbus] = Modbus.Connection(
        cfg.host,
        cfg.port;
        device_id = cfg.device_id,
        timeout = cfg.timeout,
        retries = cfg.retries,
        retry_delay = cfg.retry_delay,
        fail_after = cfg.fail_after,
        retry = cfg.retry,
        retry_max = cfg.retry_max,
        retry_stable = cfg.retry_stable,
    )
    polls = context(app).config.settings.polls
    add_handle!(app, "command", TrigState(context(app).config.commands.command_entity), on_solis_command)
    add_handle!(app, "energy_status", TrigEvery(polls.energy_status.offset, polls.energy_status.interval), on_solis_energy_status)
    add_handle!(app, "pv_ac", TrigEvery(polls.pv_ac.offset, polls.pv_ac.interval), on_solis_pv_ac)
    add_handle!(app, "battery_energy", TrigEvery(polls.battery_energy.offset, polls.battery_energy.interval), on_solis_battery_energy)
    add_handle!(app, "grid", TrigEvery(polls.grid.offset, polls.grid.interval), on_solis_grid)
    add_handle!(app, "schedule", TrigEvery(polls.schedule.offset, polls.schedule.interval), on_solis_schedule)
end

"Close the Modbus connection."
function terminate!(app::AppSolis)
    conn = get(context(app).state, :modbus, nothing)
    conn === nothing || Modbus.close!(conn)
end

# -----------------------------------------------------------------------------
# Handlers
# -----------------------------------------------------------------------------

"Poll the PV totals, inverter status, temperature, frequency and faults (registers 33029 to 33121)."
function on_solis_energy_status(app, _)
    conn = solis_conn(app)
    state = StepBase.PipelineState(nothing; trig = "energy_status")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 4, first = 33029, last = 33121, state)
        state.bufferpos = 1
    end
    state.stop == StepBase.OK || return (Modbus.process_writes!(conn); nothing)
    StepBase.section(state; log = true) do
        state.bufferpos = 1
        StepBuffer.read_uint32(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_t", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 5
        StepBuffer.read_uint32(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_m", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 9
        StepBuffer.read_uint32(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_m_1", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 13
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_d", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 15
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_d_1", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 17
        StepBuffer.read_uint32(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_y", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 21
        StepBuffer.read_uint32(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_energy_y_1", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 85
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_dcbus_voltage", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 129
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_temp", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 131
        StepBuffer.read_uint16_scale(; state, scale = 0.01, digits = 2)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_freq", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 175
        StepBuffer.read_uint16(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_fault1", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 177
        StepBuffer.read_uint16(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_fault2", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 179
        StepBuffer.read_uint16(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_fault3", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 181
        StepBuffer.read_uint16(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_fault4", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 183
        StepBuffer.read_uint16(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_fault5", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 185
        StepBuffer.read_uint16(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_status", state)
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"Poll the PV strings and the inverter AC values (registers 33049 to 33084)."
function on_solis_pv_ac(app, _)
    conn = solis_conn(app)
    state = StepBase.PipelineState(nothing; trig = "pv_ac")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 4, first = 33049, last = 33084, state)
        state.bufferpos = 1
    end
            state.stop == StepBase.OK || return (Modbus.process_writes!(conn); nothing)
    StepBase.section(state; log = true) do
        state.bufferpos = 1
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc1_voltage", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 3
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc1_current", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 5
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc2_voltage", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 7
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc2_current", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 17
        StepBuffer.read_uint32(; state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc_power", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 49
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_voltage", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 53
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_current", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 57
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_power_act", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 61
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_power_react", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 65
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_power_appar", state)
    end
            Modbus.process_writes!(conn)
    return nothing
end

"Poll the battery, home, backup, grid power and energy totals (registers 33133 to 33180)."
function on_solis_battery_energy(app, _)
    conn = solis_conn(app)
    state = StepBase.PipelineState(nothing; trig = "battery_energy")
    direction = Ref(1)
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 4, first = 33133, last = 33180, state)
        state.bufferpos = 1
    end
            state.stop == StepBase.OK || return (Modbus.process_writes!(conn); nothing)
    StepBase.section(state; log = true) do
        state.bufferpos = 1
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_battery_voltage", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 3
        StepBuffer.read_sint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_battery_current", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 5
        StepBuffer.read_uint16(; state)
        direction[] = state.data
        Hass.StepHass.set_sensor(; id = "sensor.solis_battery_direction", state)
    end
    for (offset, scale, entity) in (
        (6, 0.1, "sensor.solis_inverter_llcbus_voltage"),
        (8, 0.1, "sensor.solis_backup_voltage"),
        (10, 0.1, "sensor.solis_backup_current"),
    )
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint16_scale(; state, scale, digits = 1)
            Hass.StepHass.set_sensor(; id = entity, state)
        end
    end
    for (offset, entity) in (
        (12, "sensor.solis_battery_cap"),
        (14, "sensor.solis_battery_health"),
        (16, "sensor.solis_battery_fault1"),
        (18, "sensor.solis_battery_fault2"),
    )
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint16(; state)
            Hass.StepHass.set_sensor(; id = entity, state)
        end
    end
    for (offset, entity) in ((20, "sensor.solis_home_power"), (22, "sensor.solis_backup_power"))
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint16_scale(; state, scale = 0.001, digits = 3)
            Hass.StepHass.set_sensor(; id = entity, state)
        end
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 25
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        state.data *= direction[]
        Hass.StepHass.set_sensor(; id = "sensor.solis_battery_power", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 29
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_inverter_grid_power", state)
    end
    for (offset, entity) in (
        (48, "sensor.solis_battery_energy_charge_t"),
        (56, "sensor.solis_battery_energy_discharge_t"),
        (64, "sensor.solis_grid_energy_cons_t"),
        (72, "sensor.solis_grid_energy_prod_t"),
        (80, "sensor.solis_home_energy_t"),
    )
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint32(; state)
            Hass.StepHass.set_sensor(; id = entity, state)
        end
    end
    for (offset, entity) in (
        (52, "sensor.solis_battery_energy_charge_d"),
        (54, "sensor.solis_battery_energy_charge_d_1"),
        (60, "sensor.solis_battery_energy_discharge_d"),
        (62, "sensor.solis_battery_energy_discharge_d_1"),
        (68, "sensor.solis_grid_energy_cons_d"),
        (70, "sensor.solis_grid_energy_cons_d_1"),
        (76, "sensor.solis_grid_energy_prod_d"),
        (78, "sensor.solis_grid_energy_prod_d_1"),
        (84, "sensor.solis_home_energy_d"),
        (86, "sensor.solis_home_cons_d_1"),
    )
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
            Hass.StepHass.set_sensor(; id = entity, state)
        end
    end
    timestamp_state = StepBase.PipelineState(localtime_iso(app); trig = "timestamp")
    StepBase.section(timestamp_state; log = true) do
        Hass.StepHass.set_timestamp(; prefix = "sensor.$(context(app).config.monitor_prefix)", state = timestamp_state)
    end
    Modbus.process_writes!(conn)
    return nothing
end

"Poll the grid voltage, current and power (registers 33251 to 33274)."
function on_solis_grid(app, _)
    conn = solis_conn(app)
    state = StepBase.PipelineState(nothing; trig = "grid")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 4, first = 33251, last = 33274, state)
        state.bufferpos = 1
    end
            state.stop == StepBase.OK || return (Modbus.process_writes!(conn); nothing)
    StepBase.section(state; log = true) do
        state.bufferpos = 1
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_voltage", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 3
        StepBuffer.read_uint16_scale(; state, scale = 0.01, digits = 2)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_current", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 13
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_power_act", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 25
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_power_react", state)
    end
    StepBase.section(state; log = true) do
        state.bufferpos = 41
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_power_appar", state)
    end
            Modbus.process_writes!(conn)
    return nothing
end

"Poll the charge schedule: mode bits, charge and discharge currents and times (registers 43110 to 43150)."
function on_solis_schedule(app, _)
    conn = solis_conn(app)
    state = StepBase.PipelineState(nothing; trig = "schedule")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.read_buffer(; conn, fc = 3, first = 43110, last = 43150, state)
        state.bufferpos = 1
    end
            state.stop == StepBase.OK || return (Modbus.process_writes!(conn); nothing)
    for (bit, entity) in (
        (5, "binary_sensor.solis_s_gridcharge"),
        (3, "binary_sensor.solis_s_battwakeup"),
        (2, "binary_sensor.solis_s_offgrid"),
        (1, "binary_sensor.solis_s_tcharge"),
        (0, "binary_sensor.solis_s_spontaneous"),
    )
        StepBase.section(state; log = true) do
            state.bufferpos = 1
            StepBuffer.read_uint16(; state)
            state.data = (state.data & (1 << bit)) != 0
            Hass.StepHass.set_binary_sensor(; id = entity, state)
        end
    end
    for (offset, scale, digits, entity) in ((62, 0.1, 1, "sensor.solis_tcharge_current"), (64, 0.1, 1, "sensor.solis_tdischarge_current"))
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint16_scale(; state, scale, digits)
            Hass.StepHass.set_sensor(; id = entity, state)
        end
    end
    for (offset, entity) in (
        (66, "sensor.solis_tcharge_hstart"),
        (68, "sensor.solis_tcharge_mstart"),
        (70, "sensor.solis_tcharge_hend"),
        (72, "sensor.solis_tcharge_mend"),
        (74, "sensor.solis_tdischarge_hstart"),
        (76, "sensor.solis_tdischarge_mstart"),
        (78, "sensor.solis_tdischarge_hend"),
        (80, "sensor.solis_tdischarge_mend"),
    )
        StepBase.section(state; log = true) do
            state.bufferpos = offset + 1
            StepBuffer.read_uint16(; state)
            Hass.StepHass.set_sensor(; id = entity, state)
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
Write one register for a command `name:value` of the command entity, e.g. `set_c_cur:16`; unknown names and values that are no
number are ignored.

# Arguments
- `app`: the app.
- `data`: state change of the command entity.
"""
function on_solis_command(app, data)
    command = get(data, "new", nothing)
    command isa AbstractString && occursin(':', command) || return nothing
    name, value = split(command, ':'; limit = 2)
    addresses = Dict(
        "set_c_cur" => 43141,
        "set_c_hstrt" => 43143,
        "set_c_mstrt" => 43144,
        "set_c_hend" => 43145,
        "set_c_mend" => 43146,
        "set_d_cur" => 43142,
        "set_d_hstrt" => 43147,
        "set_d_mstrt" => 43148,
        "set_d_hend" => 43149,
        "set_d_mend" => 43150,
        "set_mode" => 43110,
    )
    haskey(addresses, name) || return nothing
    parsed = tryparse(Int, strip(value))
    parsed === nothing && (@error("Solis command $command: value is no number"); return nothing)
    @info("Solis $name: write $value")
    state = StepBase.PipelineState(parsed; trig = "solis_command")
    StepBase.section(state; log = true) do
        Modbus.StepModbus.write_data(; conn = solis_conn(app), fc = 6, addr = addresses[name], state)
    end
    return nothing
end
