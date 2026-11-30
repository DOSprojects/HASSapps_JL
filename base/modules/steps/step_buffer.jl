"""
Buffer steps.

Each step reads or writes the run buffer (`s.buffer`, with the read position `s.bufferpos`) to prepare it for the steps
that parse it. The byte steps expect a `Vector{UInt8}` buffer, e.g. the registers of a Modbus read packed big-endian.

Steps:
- `init_buffer`: copy `data` into the buffer and reset the read position.
- `dict_get(; key)`: replace `data` with one value of the dictionary in the buffer.
- `set_buffer_pos(; pos)`, `move_buffer_pos(; n)`: set or move the read position (1-based, in bytes).
- `read_uint16`, `read_sint16`, `read_uint32`, `read_sint32`: read a big-endian integer at the read position and advance it.
- `read_uint16_scale(scale, digits)`, `read_sint16_scale`, `read_uint32_scale`, `read_sint32_scale`: the same, then scale and round.
"""

# =============================================================================
# MODULE StepBuffer
# =============================================================================

module StepBuffer

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase: ERROR, SILENT, PipelineStop, PipelineState, StopType

# =============================================================================
# EXPORTS
# =============================================================================

export init_buffer, dict_get, set_buffer_pos, move_buffer_pos
export read_uint16, read_sint16, read_uint32, read_sint32, read_uint16_scale, read_sint16_scale, read_uint32_scale, read_sint32_scale

# =============================================================================
# BUFFER STEPS
# =============================================================================

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Initialize buffer
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

"""
Copy `value` into the run buffer and reset the read position, for the steps that parse the buffer (`int_re`, `float_re`, ...).

# Keywords
- `value=NaN`: the data to copy; when `NaN` the step copies `data`.
- `state::PipelineState`: the run state, `buffer` and `bufferpos` are set.
"""
function init_buffer(; value = NaN, state::PipelineState)
    state.buffer = deepcopy(value isa Real && isnan(value) ? state.data : value)
    state.bufferpos = 1
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Get value from dictionary in buffer
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

"""
Set `data` to the value of `key` in the run buffer, or in `value` when the buffer is no dictionary. A `null` value stops
the run with `SILENT`, so the next step does not write a missing value.

# Keywords
- `value=NaN`: the data, used when the buffer is no dictionary; when `NaN` the step uses `data`.
- `key`: the dictionary key to read.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when `key` is missing. Use `SILENT` when a missing key is no failure.
"""
function dict_get(; value = NaN, key, state::PipelineState, stoptype::StopType = ERROR)
    fallback = value isa Real && isnan(value) ? state.data : value
    source = state.buffer isa AbstractDict ? state.buffer : fallback isa AbstractDict ? fallback : nothing
    source !== nothing && haskey(source, key) || throw(PipelineStop("Key $key not found in payload", stoptype))
    result = source[key]
    result === nothing && throw(PipelineStop("Key $key has no value", SILENT))
    state.data = result
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Set the read position of the buffer
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

"""
Set the read position of the run buffer to `pos` (1-based, in bytes).

# Keywords
- `pos::Integer`: new read position, at least 1.
- `state::PipelineState`: the run state, `bufferpos` is set.
- `stoptype::StopType=ERROR`: stop type when `pos` is below 1.
"""
function set_buffer_pos(; pos::Integer, state::PipelineState, stoptype::StopType = ERROR)
    pos >= 1 || throw(PipelineStop("Negative buffer position: $pos", stoptype))
    state.bufferpos = pos
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Move the read position of the buffer (relative)
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

"""
Move the read position of the run buffer by `n` bytes.

# Keywords
- `n::Integer`: bytes to move, negative moves back.
- `state::PipelineState`: the run state, `bufferpos` is set.
- `stoptype::StopType=ERROR`: stop type when the new position is below 1.
"""
function move_buffer_pos(; n::Integer, state::PipelineState, stoptype::StopType = ERROR)
    new_pos = state.bufferpos + n
    new_pos >= 1 || throw(PipelineStop("Negative buffer position: $new_pos", stoptype))
    state.bufferpos = new_pos
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Read integers from the buffer (big-endian)
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

"Read a big-endian integer of type `T` at the read position and advance it; a short or missing buffer stops with `ERROR`."
function _read_int(; state::PipelineState, type::Type{T}, stoptype::StopType) where {T<:Integer}
    n = sizeof(T)
    buf = state.buffer
    pos = state.bufferpos
    buf isa AbstractVector{UInt8} && pos >= 1 && pos + n - 1 <= length(buf) ||
        throw(PipelineStop("Unable to read $(lowercase(string(T))) at position $pos", stoptype))
    raw = zero(unsigned(T))
    for i = 0:(n-1)
        raw = (raw << 8) | buf[pos+i]
    end
    state.bufferpos = pos + n
    return reinterpret(T, raw)
end

# The steps below are generated in a loop.
for (name, T) in ((:read_uint16, UInt16), (:read_sint16, Int16), (:read_uint32, UInt32), (:read_sint32, Int32))
    scaled = Symbol(name, :_scale)
    @eval begin
        function $name(; state::PipelineState, stoptype::StopType = ERROR)
            state.data = Int(_read_int(; state, type = $T, stoptype))
            return nothing
        end

        function $scaled(; scale::Real, digits::Integer, state::PipelineState, stoptype::StopType = ERROR)
            state.data = round(Int(_read_int(; state, type = $T, stoptype)) * scale; digits)
            return nothing
        end
    end
end

end # module StepBuffer
