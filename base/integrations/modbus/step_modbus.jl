"""
Modbus pipeline steps.

Steps for pipelines that talk to a Modbus device. A step takes keyword arguments only, like the steps of the `Step*` modules:
`step(; conn, ..., state, stoptype = ERROR)`. A failed read or invalid write data ends the run with `stoptype`; use `StepBase.section` to isolate that.

Steps:
- `read_buffer`: read a register range and put the registers as big-endian bytes in the run buffer.
- `write_data`: write the run `data` to a register address.
- `write_bool`: write a `Bool` `data` to a coil.
"""

# =============================================================================
# MODULE StepModbus
# =============================================================================

module StepModbus

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase
import ..Connection, ..ModbusError, ..read_registers, ..write_registers, ..write_coil

# =============================================================================
# EXPORTS
# =============================================================================

export read_buffer, write_data, write_bool

# =============================================================================
# STEPS
# =============================================================================

"""
Read the registers `first` to `last` (both included) of the device and put them as big-endian bytes in the buffer of the run,
with the read position at the first byte, for the byte steps of `StepBuffer`.

# Keywords
- `conn::Connection`: connection to the device.
- `fc::Integer`: function code, `3` holding registers or `4` input registers.
- `first::Integer`, `last::Integer`: first and last register address.
- `state::StepBase.PipelineState`: the run state, `buffer` and `bufferpos` are set.
- `stoptype::StepBase.StopType=ERROR`: stop type when the read fails. `SILENT` also keeps the warning for a read that succeeded only after extra attempts quiet.
"""
function read_buffer(; conn::Connection, fc::Integer, first::Integer, last::Integer, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    attempts = Ref(0)
    state.buffer = nothing
    state.bufferpos = 1
    regs = try
        read_registers(conn, fc, first, last; attempts)
    catch e
        e isa ModbusError || rethrow()
        tries = attempts[] > 1 ? " after $(attempts[]) attempts" : ""
        throw(StepBase.PipelineStop("Modbus poll failed fc=$fc $first..$last$tries: $(e.msg)", stoptype))
    end
    stoptype == StepBase.SILENT || attempts[] <= 1 || @warn "Modbus poll fc=$fc $first..$last succeeded at attempt $(attempts[])"
    state.buffer = collect(reinterpret(UInt8, hton.(regs)))
    return nothing
end

"""
Write `data` to the register `addr`: an integer from `0` to `65535` as one register with function code `6`, or a `Vector{UInt16}` as
several registers with function code `16`. The function code must match the data. The write is sent at once, bypassing the queue, so a
failed write stops the run with `stoptype`, like [`write_bool`](@ref).

# Keywords
- `conn::Connection`: connection to the device.
- `fc::Integer`: function code, `6` write single register or `16` write multiple registers.
- `addr::Integer`: first register address.
- `queued::Bool=false`: queue the write instead of sending it at once; a failed write is then retried and dropped with a log error by `process_writes!` and does not stop the run.
- `state::StepBase.PipelineState`: the run state, `data` is written.
- `stoptype::StepBase.StopType=ERROR`: stop type when `fc` is no `6` or `16`, `data` does not fit it, or the write fails.
"""
function write_data(; conn::Connection, fc::Integer, addr::Integer, queued::Bool = false, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    data = state.data
    valid = if fc == 6
        data isa Integer && 0 <= data <= typemax(UInt16)
    elseif fc == 16
        data isa Vector{UInt16}
    else
        false
    end
    valid || throw(StepBase.PipelineStop("write_data fc=$fc needs an integer 0..65535 (fc 6) or a Vector{UInt16} (fc 16), got $(repr(data))", stoptype))
    try
        write_registers(conn, addr, data; queued)
    catch e
        e isa ModbusError || rethrow()
        throw(StepBase.PipelineStop("Modbus write failed fc=$fc $addr: $(e.msg)", stoptype))
    end
    return nothing
end

"""
Write a `Bool` `data` to the coil `addr` with function code `5`. The coil is written at once and a failed write stops the run with `stoptype`,
unlike [`write_data`](@ref), which queues its write.

# Keywords
- `conn::Connection`: connection to the device.
- `addr::Integer`: coil address.
- `state::StepBase.PipelineState`: the run state, `data` is written.
- `stoptype::StepBase.StopType=ERROR`: stop type when `data` is no `Bool` or the write fails.
"""
function write_bool(; conn::Connection, addr::Integer, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    state.data isa Bool || throw(StepBase.PipelineStop("write_bool needs a Bool, got $(repr(state.data))", stoptype))
    try
        write_coil(conn, addr, state.data; force = true)
    catch e
        e isa ModbusError || rethrow()
        throw(StepBase.PipelineStop("Modbus coil write failed $addr: $(e.msg)", stoptype))
    end
    return nothing
end

end # module StepModbus
