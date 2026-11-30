"""Modbus-backed device implementation."""

"""
Modbus command-backed device.

# Fields
- `base::DeviceBase`: state shared by all devices.
- `connection::Modbus.Connection`: connection to the device.
- `pattern::Symbol`: `:coil` writes a coil, anything else writes a register.
- `on_addr::Int`: address that is written to switch on.
- `off_addr::Int`: address that is written to switch off.
- `on_value::Int`: register value that switches on.
- `off_value::Int`: register value that switches off.
- `read_start::Union{Int,Nothing}`: first register to read back, `nothing` for no read back.
- `read_end::Union{Int,Nothing}`: last register to read back.
- `read_fc::Int`: function code of the read back.
- `readback::Vector{UInt16}`: registers read by the last `refresh!`.
"""
mutable struct DeviceModbus
    base::DeviceBase
    connection::Modbus.Connection
    pattern::Symbol
    on_addr::Int
    off_addr::Int
    on_value::Int
    off_value::Int
    read_start::Union{Int,Nothing}
    read_end::Union{Int,Nothing}
    read_fc::Int
    readback::Vector{UInt16}
end

export DeviceModbus

"""
Create a Modbus device.

# Arguments
- `name`, `entity`, `command_entity`: see `DeviceBase`.
- `connection`: Modbus connection.
- `pattern`: `:coil` or a register write.
- `on_addr`, `off_addr`: addresses written to switch on and off.
- `on_value`, `off_value`: register values that switch on and off.

# Keywords
- `init_out`, `init_mode`: initial output and mode.
- `read_start`, `read_end`, `read_fc`: registers and function code of the read back (default function code 4).
"""
function DeviceModbus(name, entity, command_entity, connection, pattern, on_addr, off_addr, on_value, off_value;
                      init_out = false, init_mode = MANUAL, read_start = nothing, read_end = nothing, read_fc = 4)
    DeviceModbus(DeviceBase(name, entity, command_entity; init_out, init_mode), connection, pattern, Int(on_addr), Int(off_addr),
        Int(on_value), Int(off_value), read_start, read_end, Int(read_fc), UInt16[])
end

"Write the on or off command to the device."
function _send_out!(device::DeviceModbus, value::Bool)
    address = value ? device.on_addr : device.off_addr
    value_to_write = value ? device.on_value : device.off_value
    if device.pattern == :coil
        Modbus.write_coil(device.connection, address, value; force = true)
    else
        Modbus.write_registers(device.connection, address, value_to_write)
    end
    nothing
end

"Read the configured registers back into `device.readback`; nothing happens without a read range."
function refresh!(device::DeviceModbus)
    isnothing(device.read_start) && return nothing
    device.read_end::Int >= device.read_start::Int || return nothing
    device.readback = Modbus.read_registers(device.connection, device.read_fc, device.read_start::Int, device.read_end::Int)
    nothing
end
