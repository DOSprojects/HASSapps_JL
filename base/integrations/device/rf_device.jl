"""RFLink-backed device implementation."""

"""
RFLink command-backed device.

# Fields
- `base::DeviceBase`: state shared by all devices.
- `command_on::NamedTuple`: RFLink `device_id` and `command` that switch on.
- `command_off::NamedTuple`: RFLink `device_id` and `command` that switch off.
"""
mutable struct DeviceRF
    base::DeviceBase
    command_on::NamedTuple
    command_off::NamedTuple
end

export DeviceRF

"""
Create an RFLink device.

# Arguments
- `name`, `entity`, `command_entity`: see `DeviceBase`.
- `command_on`, `command_off`: RFLink `device_id` and `command` that switch on and off.

# Keywords
- `init_out`, `init_mode`: initial output and mode.
"""
function DeviceRF(name, entity, command_entity, command_on, command_off; init_out = false, init_mode = AUTO)
    DeviceRF(DeviceBase(name, entity, command_entity; init_out, init_mode), command_on, command_off)
end

"Send the on or off command through the RFLink service of Home Assistant."
function _send_out!(device::DeviceRF, value::Bool)
    command = value ? device.command_on : device.command_off
    Hass.services(Hass.client()).rflink.send_command(device_id = command.device_id, command = command.command)
    nothing
end

"An RF device has nothing to read back."
refresh!(::DeviceRF) = nothing
