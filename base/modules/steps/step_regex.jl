"""
Regex extraction steps.

Steps that read the text in the run buffer (`s.buffer`, see `init_buffer`) and extract values with a regular expression.

Steps:
- `int_re(pattern)`, `float_re(pattern, digits)`: integer or rounded float of capture group 1.
- `tstamp_re(pattern; parse)`: UNIX timestamp (`Int`) of capture group 1.
- `float_and_tstamp_re(pattern, digits; parse)`: `Dict("t" => timestamp, "v" => float)` of capture groups 1 (timestamp) and 2 (float).
- `custom_re(pattern, parse; groups)`: whatever `parse(group1, group2, ...)` returns, for values the other steps do not cover.
- `_regex_stop`, `_regex_match`, `_utc_tstamp`, `_captured_tstamp`, `_captured_float`: internal helpers.

Differences from the Python version: patterns are Julia `Regex` objects, a failed match or conversion always stops
with `ERROR`; use `section(state; stop = SILENT) do ... end` to change that. `parse` converts the captured timestamp text to a UNIX
timestamp; the default reads UTC `yymmddHHMMSS`, a function that applies a time zone can be passed instead.
"""

# =============================================================================
# MODULE StepRegex
# =============================================================================

module StepRegex

# =============================================================================
# IMPORTS
# =============================================================================

using Dates
import ..StepBase: ERROR, PipelineStop, PipelineState, StopType
import ..StepConversion: timestr_to_tstamp

# =============================================================================
# EXPORTS
# =============================================================================

export int_re, float_re, tstamp_re, float_and_tstamp_re, custom_re

# =============================================================================
# REGEX HELPERS
# =============================================================================

"Return the stop that ends a run when `pattern` failed, with the pattern and the start of the buffer in the message."
_regex_stop(; name::AbstractString, pattern::Regex, value, detail::AbstractString, stoptype::StopType) =
    PipelineStop("$name $detail, pattern=$(pattern.pattern), payload=$(first(repr(value), 240))", stoptype)

"Return the text to search: `value`, or `state.buffer` when `value` is `NaN` (not given)."
_search_text(; value = NaN, state::PipelineState) = value isa Real && isnan(value) ? state.buffer : value

"The match of `pattern` in the buffer; stops when the buffer is no text, nothing matches or fewer than `groups` groups took part."
function _regex_match(; name::AbstractString, pattern::Regex, value, groups::Integer, stoptype::StopType)
    value isa AbstractString || throw(_regex_stop(; name, pattern, value, detail = "needs a text buffer", stoptype))
    m = match(pattern, value)
    m === nothing && throw(_regex_stop(; name, pattern, value, detail = "no match", stoptype))
    length(m.captures) >= groups || throw(_regex_stop(; name, pattern, value, detail = "missing capture group($groups)", stoptype))
    any(isnothing, m.captures[1:groups]) && throw(_regex_stop(; name, pattern, value, detail = "capture group did not match", stoptype))
    return m
end

"Convert UTC `yymmddHHMMSS` text to a UNIX timestamp; the default `parse` of the timestamp steps."
function _utc_tstamp(text::AbstractString)
    state = PipelineState(text)
    timestr_to_tstamp(; state, value = text, pattern = "yymmddHHMMSS")
    return state.data
end

"Convert captured timestamp `text` with `parse` to a UNIX timestamp; a failing conversion stops with `ERROR`."
function _captured_tstamp(; name::AbstractString, pattern::Regex, text::AbstractString, parse, state::PipelineState)
    try
        return trunc(Int, parse(text))
    catch e
        throw(
            _regex_stop(;
                name,
                pattern,
                value = state.data,
                detail = "conversion failed, raw=$text, reason=$(sprint(showerror, e))",
                stoptype = ERROR,
            ),
        )
    end
end

"Convert captured `text` to a float rounded to `digits` decimals; a failing conversion stops with `ERROR`."
function _captured_float(; name::AbstractString, pattern::Regex, text::AbstractString, digits::Integer, state::PipelineState)
    v = tryparse(Float64, text)
    v === nothing && throw(_regex_stop(; name, pattern, value = state.data, detail = "conversion failed, raw=$text", stoptype = ERROR))
    return round(v; digits)
end

# =============================================================================
# REGEX STEPS
# =============================================================================

"""
Set `data` to the integer in capture group 1 of `pattern`, searched in `value`.

# Keywords
- `value=NaN`: the text to search; when `NaN` the step searches `buffer` instead.
- `pattern::Regex`: pattern with at least one capture group.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when there is no match or no integer.
"""
function int_re(; value = NaN, pattern::Regex, state::PipelineState, stoptype::StopType = ERROR)
    x = _search_text(; value, state)
    m = _regex_match(; name = "int_re", pattern, value = x, groups = 1, stoptype)
    v = tryparse(Int, m.captures[1])
    v === nothing && throw(_regex_stop(; name = "int_re", pattern, value = x, detail = "conversion failed, raw=$(m.captures[1])", stoptype))
    state.data = v
    return nothing
end

"""
Set `data` to the float in capture group 1 of `pattern`, searched in `value`, rounded to `digits` decimals.

# Keywords
- `value=NaN`: the text to search; when `NaN` the step searches `buffer` instead.
- `pattern::Regex`: pattern with at least one capture group.
- `digits::Integer`: decimals of the result.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when there is no match or no float.
"""
function float_re(; value = NaN, pattern::Regex, digits::Integer, state::PipelineState, stoptype::StopType = ERROR)
    x = _search_text(; value, state)
    m = _regex_match(; name = "float_re", pattern, value = x, groups = 1, stoptype)
    state.data = _captured_float(; name = "float_re", pattern, text = m.captures[1], digits, state)
    return nothing
end

"""
Set `data` to the UNIX timestamp (`Int`) of the text in capture group 1 of `pattern`, searched in `value`.

# Keywords
- `value=NaN`: the text to search; when `NaN` the step searches `buffer` instead.
- `pattern::Regex`: pattern with at least one capture group.
- `parse`: function that converts the captured text to a UNIX timestamp, for example with a time zone.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when there is no match.
"""
function tstamp_re(; value = NaN, pattern::Regex, parse = _utc_tstamp, state::PipelineState, stoptype::StopType = ERROR)
    x = _search_text(; value, state)
    m = _regex_match(; name = "tstamp_re", pattern, value = x, groups = 1, stoptype)
    state.data = _captured_tstamp(; name = "tstamp_re", pattern, text = m.captures[1], parse, state)
    return nothing
end

"""
Set `data` to `Dict("t" => timestamp, "v" => value)` from `value`: capture group 1 is the timestamp text (see
[`tstamp_re`](@ref)), group 2 the float, rounded to `digits` decimals.

# Keywords
- `value=NaN`: the text to search; when `NaN` the step searches `buffer` instead.
- `pattern::Regex`: pattern with at least two capture groups.
- `digits::Integer`: decimals of the float.
- `parse`: function that converts the captured timestamp text to a UNIX timestamp.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when there is no match or a conversion fails.
"""
function float_and_tstamp_re(;
    value = NaN,
    pattern::Regex,
    digits::Integer,
    parse = _utc_tstamp,
    state::PipelineState,
    stoptype::StopType = ERROR,
)
    x = _search_text(; value, state)
    m = _regex_match(; name = "float_and_tstamp_re", pattern, value = x, groups = 2, stoptype)
    t = _captured_tstamp(; name = "float_and_tstamp_re", pattern, text = m.captures[1], parse, state)
    v = _captured_float(; name = "float_and_tstamp_re", pattern, text = m.captures[2], digits, state)
    state.data = Dict{String,Any}("t" => t, "v" => v)
    return nothing
end

"""
Set `data` to what `parse` makes of the capture groups of `pattern`, searched in `value`. Use it when none of the other
regex steps fits, for example a text value, a scaled number or a tuple of several groups.

`parse` is called with the captured texts as separate arguments: `parse(group1, group2, ...)`. Its result becomes `data`.

# Keywords
- `value=NaN`: the text to search; when `NaN` the step searches `buffer` instead.
- `pattern::Regex`: pattern with at least `groups` capture groups.
- `parse`: function that converts the captured texts to the result; it throws to reject a value.
- `groups::Integer=1`: number of capture groups passed to `parse`.
- `state::PipelineState`: the run state, `data` is set.
- `stoptype::StopType=ERROR`: stop type when there is no match or `parse` throws.
"""
function custom_re(; value = NaN, pattern::Regex, parse, groups::Integer = 1, state::PipelineState, stoptype::StopType = ERROR)
    x = _search_text(; value, state)
    m = _regex_match(; name = "custom_re", pattern, value = x, groups, stoptype)
    texts = m.captures[1:groups]
    try
        state.data = parse(texts...)
    catch e
        throw(_regex_stop(; name = "custom_re", pattern, value = x, detail = "conversion failed, raw=$(join(texts, ",")), reason=$(sprint(showerror, e))", stoptype))
    end
    return nothing
end

end # module StepRegex
