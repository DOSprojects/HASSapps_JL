"""
HTTP call pipeline steps.

Steps for pipelines that call a web service. A step takes keyword arguments only, like the steps of the `Step*` modules:
`step(; url, ..., state, stoptype = ERROR)`. A failed request or a rejected payload ends the run with `stoptype`; use `StepBase.section` to isolate that.
A request that needed more than one attempt logs a warning, unless `stoptype` is `SILENT`.

Steps:
- `fetch_http`: fetch a URL and put the decoded response in `data` and `buffer` of the run.
"""

# =============================================================================
# MODULE StepHttpCall
# =============================================================================

module StepHttpCall

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase
import ..request

# =============================================================================
# EXPORTS
# =============================================================================

export fetch_http

# =============================================================================
# STEPS
# =============================================================================

"""
Fetch `url` and put the decoded response in `data` and `buffer` of the run, reset the read position and keep
whether it was JSON in `state.vars[:is_json]`. A failed request stops the run with `stoptype` and the reason and the number of attempts as message.

# Keywords
- `url::AbstractString`: URL to call.
- `state::StepBase.PipelineState`: the run state, `data`, `buffer` and `bufferpos` are set.
- `stoptype::StepBase.StopType=ERROR`: stop type when the request fails or the payload is not accepted; `SILENT` also silences the retry warning.
- `method::AbstractString="GET"`, `query`, `headers`, `json`, `timeout::Real=10`, `retries`, `retry_delay`, `fail_after`, `retry`, `retry_max`: see [`request`](@ref).
- `accept::Union{Function,Nothing}=nothing`: `payload -> Bool`; a payload that is not accepted stops the run with `stoptype`.
"""
function fetch_http(;
    url::AbstractString,
    state::StepBase.PipelineState,
    stoptype::StepBase.StopType = StepBase.ERROR,
    method::AbstractString = "GET",
    query = nothing,
    headers = Pair{String,String}[],
    json = nothing,
    timeout::Real = 10,
    retries::Integer = 0,
    retry_delay::Real = 1,
    fail_after::Integer = 3,
    retry::Real = 5,
    retry_max::Real = 120,
    accept::Union{Function,Nothing} = nothing,
)
    attempts = Ref(0)
    result = try
        request(method, url; query, headers, json, timeout, retries, retry_delay, fail_after, retry, retry_max, attempts)
    catch e
        tries = attempts[] > 1 ? " after $(attempts[]) attempts" : ""
        throw(StepBase.PipelineStop("HTTP request failed$tries: " * first(sprint(showerror, e), 300), stoptype))
    end
    stoptype == StepBase.SILENT || attempts[] <= 1 || @warn "HTTP $method $url succeeded at attempt $(attempts[])"
    accept === nothing || Base.invokelatest(accept, result.data) || throw(StepBase.PipelineStop("HTTP payload rejected", stoptype))
    state.data = result.data
    state.buffer = result.data
    state.bufferpos = 1
    state.vars[:is_json] = result.is_json
    return nothing
end

end # module StepHttpCall
