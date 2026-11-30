"""
Value conversion steps.

Each step is a function `step(; value = NaN, state, ..., stoptype)` that reads the input (`data` when `value` is `NaN`), converts it and stores the
result in `data`. A failed conversion stops the run with `stoptype` (default `ERROR`).

Differences from the Python version: no time zone database, a fixed UTC `offset` is used, timestamp strings use Julia
date patterns (`yymmddHHMMSS`, not `%y%m%d%H%M%S`), and a failed conversion always stops with `ERROR` unless `stoptype`
is given.

Steps:
- `to_bool`, `to_int`: plain steps without settings.
- `to_compass`: a direction in degrees as compass point (N, NNE, ...), see `compass_point`.
- `to_float(digits)`, `float_scale(scale, digits)`, `float_o_scale(offset1, scale, offset2, digits)`: float conversion with rounding, scaling and offsets.
- `timestr_to_tstamp(pattern; offset)`, `tstamp_to_timestr(; offset)`: convert between timestamp strings and Unix time.
"""

# =============================================================================
# MODULE StepConversion
# =============================================================================

module StepConversion

# =============================================================================
# IMPORTS
# =============================================================================

using Dates
import ..StepBase: ERROR, PipelineStop, PipelineState, StopType

# =============================================================================
# EXPORTS
# =============================================================================

export to_bool, to_int, to_compass, compass_point, to_float, float_scale, float_o_scale, timestr_to_tstamp, tstamp_to_timestr

# =============================================================================
# STEPS
# =============================================================================

"Text that `to_bool` accepts, in lower case, and its value."
const BOOL_TEXT = Dict("1" => true, "true" => true, "on" => true, "0" => false, "false" => false, "off" => false)

"""
Convert `value` to `Bool` in `data`. Numbers are true when non-zero; text must be 1/true/on or 0/false/off (any case).
Anything else stops.

# Keywords
- `value=NaN`: the value to convert; when `NaN` the step uses `data` instead.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when the conversion fails.
"""
function to_bool(; value = NaN, state::PipelineState, stoptype::StopType = ERROR)
    x = value isa Real && isnan(value) ? state.data : value
    if x isa Real && !isnan(x)
        state.data = !iszero(x)
    elseif x isa AbstractString && haskey(BOOL_TEXT, lowercase(strip(x)))
        state.data = BOOL_TEXT[lowercase(strip(x))]
    else
        throw(PipelineStop("to_bool conversion failed, value=$(repr(x))", stoptype))
    end
    return nothing
end

"""
Convert `value` to `Int` in `data`. Floats truncate, strings must hold an integer.

# Keywords
- `value=NaN`: the value to convert; when `NaN` the step uses `data` instead.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when the conversion fails.
"""
function to_int(; value = NaN, state::PipelineState, stoptype::StopType = ERROR)
    x = value isa Real && isnan(value) ? state.data : value
    if x isa AbstractString
        v = tryparse(Int, strip(x))
    elseif x isa Integer && typemin(Int) <= x <= typemax(Int)
        v = Int(x)
    elseif x isa AbstractFloat && isfinite(x) && abs(x) < 2.0^63
        v = trunc(Int, x)
    else
        v = nothing
    end
    v === nothing && throw(PipelineStop("to_int conversion failed, value=$(repr(x))", stoptype))
    state.data = v
    return nothing
end

"""
Return the compass point (`"N"`, `"NNE"`, ... `"NNW"`) of a direction in degrees; 360 wraps to north.

# Arguments
- `degrees::Real`: direction in degrees.
"""
function compass_point(degrees::Real)
    points = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
    return points[Int(floor((degrees+11.25)/22.5))%16+1]
end

"""
Replace a direction in degrees in `data` by its compass point, see [`compass_point`](@ref). Anything but a number stops.

# Keywords
- `value=NaN`: the direction in degrees; when `NaN` the step uses `data` instead.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when `value` is not a number.
"""
function to_compass(; value = NaN, state::PipelineState, stoptype::StopType = ERROR)
    x = value isa Real && isnan(value) ? state.data : value
    x isa Real || throw(PipelineStop("to_compass conversion failed, value=$(repr(x))", stoptype))
    state.data = compass_point(x)
    return nothing
end

"""
Convert `value` to `Float64` in `data`, rounded to `digits` decimals.

# Keywords
- `value=NaN`: the value to convert, a number or text; when `NaN` the step uses `data` instead.
- `digits::Integer`: decimals of the result.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when the conversion fails.
"""
function to_float(; value = NaN, digits::Integer, state::PipelineState, stoptype::StopType = ERROR)
    x = value isa Real && isnan(value) ? state.data : value
    v = x isa AbstractString ? tryparse(Float64, strip(x)) : x
    v isa Real || throw(PipelineStop("to_float conversion failed, value=$(repr(x))", stoptype))
    state.data = round(Float64(v); digits)
    return nothing
end

"""
Multiply `value` by `scale` in `data`, rounded to `digits` decimals.

# Keywords
- `value=NaN`: the value to convert, a number or text; when `NaN` the step uses `data` instead.
- `scale::Real`: factor to multiply by.
- `digits::Integer`: decimals of the result.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when the conversion fails.
"""
function float_scale(; value = NaN, scale::Real, digits::Integer, state::PipelineState, stoptype::StopType = ERROR)
    x = value isa Real && isnan(value) ? state.data : value
    v = x isa AbstractString ? tryparse(Float64, strip(x)) : x
    v isa Real || throw(PipelineStop("float_scale conversion failed, value=$(repr(x))", stoptype))
    state.data = round(Float64(v) * scale; digits)
    return nothing
end

"""
Apply `(value + offset1) * scale + offset2` in `data`, rounded to `digits` decimals.

# Keywords
- `value=NaN`: the value to convert, a number or text; when `NaN` the step uses `data` instead.
- `offset1::Real`: offset added before scaling.
- `scale::Real`: factor to multiply by.
- `offset2::Real`: offset added after scaling.
- `digits::Integer`: decimals of the result.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when the conversion fails.
"""
function float_o_scale(;
    value = NaN,
    offset1::Real,
    scale::Real,
    offset2::Real,
    digits::Integer,
    state::PipelineState,
    stoptype::StopType = ERROR,
)
    x = value isa Real && isnan(value) ? state.data : value
    v = x isa AbstractString ? tryparse(Float64, strip(x)) : x
    v isa Real || throw(PipelineStop("float_o_scale conversion failed, value=$(repr(x))", stoptype))
    state.data = round((Float64(v) + offset1) * scale + offset2; digits)
    return nothing
end

"""
Parse `value` with the Julia date `pattern` (e.g. `"yymmddHHMMSS"`) into a UNIX timestamp in `data`.
The text is local time at `offset` seconds ahead of UTC (default UTC).

# Keywords
- `value=NaN`: the text to parse; when `NaN` the step uses `data` instead.
- `pattern::AbstractString`: Julia date pattern of the text.
- `offset::Real=0`: seconds the local time is ahead of UTC.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when the text does not match `pattern`.
"""
function timestr_to_tstamp(; value = NaN, pattern::AbstractString, offset::Real = 0, state::PipelineState, stoptype::StopType = ERROR)
    x = value isa Real && isnan(value) ? state.data : value
    fmt = DateFormat(pattern)
    twodigit = occursin("yy", pattern) && !occursin("yyyy", pattern)
    parsed = tryparse(DateTime, string(x), fmt)
    parsed === nothing && throw(PipelineStop("timestr_to_tstamp conversion failed, value=$(repr(x)), pattern=$(repr(pattern))", stoptype))
    twodigit && (parsed += Year(year(parsed) <= 68 ? 2000 : 1900))
    state.data = datetime2unix(parsed) - offset
    return nothing
end

"Return the `+02:00` style suffix of an offset in seconds."
function offset_suffix(offset::Real)
    minutes = round(Int, abs(offset) / 60)
    return string(offset < 0 ? '-' : '+', lpad(minutes ÷ 60, 2, '0'), ':', lpad(minutes % 60, 2, '0'))
end

"""
Convert a UNIX timestamp `value` to an ISO 8601 string in `data`, at `offset` seconds ahead of UTC (default UTC).
Fractions are kept to milliseconds. Timestamps beyond year 9999 stop.

# Keywords
- `value=NaN`: the UNIX timestamp; when `NaN` the step uses `data` instead.
- `offset::Real=0`: seconds ahead of UTC for the result.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when `value` is out of range.
"""
function tstamp_to_timestr(; value = NaN, offset::Real = 0, state::PipelineState, stoptype::StopType = ERROR)
    t = value isa Real && isnan(value) ? state.data : value
    t isa Real && isfinite(t) && abs(t + offset) < 2.5e11 ||
        throw(PipelineStop("tstamp_to_timestr conversion failed, value=$(repr(t))", stoptype))
    state.data = string(unix2datetime(t + offset), offset_suffix(offset))
    return nothing
end

end # module StepConversion
