"""Shared controllable-device types for RF and Modbus devices.

A device has an output (`on` or `off`), a mode (`MANUAL` or `AUTO`) and an automatic request (`iauto`). Commands are numbers, sent
through the command entity of the device: the manual and automatic requests, the mode and a refresh. The device state is
published to its entity with the mode and the request as attributes.

# Types
- `DeviceBase`: state shared by all devices. `DeviceRF` and `DeviceModbus`: devices that switch through RFLink or Modbus.

# Functions
- `process_command!`: execute one command. `set_auto!`: set the automatic request. `publish!`: write the state to Home Assistant.
- `refresh!`: read back the state of a Modbus device.
"""
module Device

import ..HA_Core
import ..Hass
import ..Modbus

"Operating mode of a device: switched by hand or by the automatic request."
@enum DeviceMode::UInt8 begin
    MANUAL = 0
    AUTO = 1
end

"Command: switch the output off by hand."
const MAN_OFF = 1

"Command: switch the output on by hand."
const MAN_ON = 2

"Command: the automatic request is off."
const AUTO_OFF = 4

"Command: the automatic request is on."
const AUTO_ON = 8

"Command: change to manual mode."
const MODE_MAN = 16

"Command: change to automatic mode."
const MODE_AUTO = 32

"Command: read the state of the device again."
const REFRESH = 256

"""
Common controllable device state and command semantics.

# Fields
- `name::String`: name of the device.
- `entity::String`: entity that shows the output.
- `command_entity::String`: entity that receives the commands.
- `out::Bool`: output state, true is on.
- `mode::DeviceMode`: `MANUAL` or `AUTO`.
- `iauto::Bool`: automatic request, followed in `AUTO` mode.
"""
mutable struct DeviceBase
    name::String
    entity::String
    command_entity::String
    out::Bool
    mode::DeviceMode
    iauto::Bool
end

export DeviceMode, MANUAL, AUTO, MAN_OFF, MAN_ON, AUTO_OFF, AUTO_ON, MODE_MAN, MODE_AUTO, REFRESH
export DeviceBase, DeviceRF, DeviceModbus, process_command!, set_auto!, publish!, refresh!

"""
Create the state of a device.

# Arguments
- `name`: name of the device.
- `entity`: entity that shows the output.
- `command_entity`: entity that receives the commands.

# Keywords
- `init_out=false`: initial output.
- `init_mode=AUTO`: initial mode; `true` starts in `AUTO`, `false` in `MANUAL`.
"""
function DeviceBase(name, entity, command_entity; init_out = false, init_mode = AUTO)
    DeviceBase(String(name), String(entity), String(command_entity), Bool(init_out), init_mode ? AUTO : MANUAL, false)
end

include("rf_device.jl")
include("modbus_device.jl")

"Return the `DeviceBase` of a device."
_base(device) = device.base

"Send the output to the device, keep it and publish the state."
function _set_out!(device, value::Bool)
    _send_out!(device, value)
    _base(device).out = value
    publish!(device)
end

"""
Execute one command: a manual or automatic request, a change of mode or a refresh; a `0` or a `Bool` is ignored. The state is
published afterwards.

# Arguments
- `device`: the device.
- `command`: command number, or a state change with the command in `"new"`.
"""
function process_command!(device, command)
    value = command isa AbstractDict ? get(command, "new", nothing) : command
    value isa Bool && return nothing
    parsed = tryparse(Int, string(value))
    parsed === nothing || parsed == 0 && return nothing
    if parsed == MAN_OFF
        _base(device).out && _set_out!(device, false)
    elseif parsed == MAN_ON
        !_base(device).out && _set_out!(device, true)
    elseif parsed == AUTO_OFF
        _base(device).iauto = false
        _base(device).mode == AUTO && _base(device).out && _set_out!(device, false)
    elseif parsed == AUTO_ON
        _base(device).iauto = true
        _base(device).mode == AUTO && !_base(device).out && _set_out!(device, true)
    elseif parsed == MODE_MAN
        _base(device).mode = MANUAL
    elseif parsed == MODE_AUTO
        _base(device).mode = AUTO
        _base(device).out != _base(device).iauto && _set_out!(device, _base(device).iauto)
    elseif parsed == REFRESH
        refresh!(device)
    end
    publish!(device)
    nothing
end

"""
Set the automatic request; in `AUTO` mode the output follows it.

# Arguments
- `device`: the device.
- `value::Bool`: the request.
"""
function set_auto!(device, value::Bool)
    _base(device).iauto == value && return nothing
    _base(device).iauto = value
    _base(device).mode == AUTO && _base(device).out != value && _set_out!(device, value)
    publish!(device)
    nothing
end

"""
Write the output of the device to its entity, with the mode, the automatic request and, for a Modbus device, the connection and
the values read back as attributes.

# Arguments
- `device`: the device.
"""
function publish!(device)
    base = _base(device)
    attrs = Dict{String,Any}("mode" => base.mode == AUTO, "iauto" => base.iauto, "cmd" => 0)
    if device isa DeviceModbus
        attrs["modbus_pattern"] = String(device.pattern)
        attrs["modbus_host"] = device.connection.host
        attrs["modbus_port"] = device.connection.port
        isempty(device.readback) || (attrs["modbus_readback"] = device.readback)
    end
    Hass.set_state(Hass.client(), base.entity, base.out ? "on" : "off"; attributes = attrs)
    nothing
end

end
