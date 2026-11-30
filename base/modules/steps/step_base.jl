"""
Core pipeline state and section boundaries.

`PipelineState` carries one callback's payload, parsing buffer, shared values and last section result. Steps receive the
state and current value directly; stateful steps keep persistent state in their own objects. `PipelineStop` classifies
an expected step stop, and `section` isolates one group of step calls so later groups can continue.

Main types and functions: `StopType` classifies section results; `PipelineStop` reports an expected stop; `PipelineState` stores
callback state; `apply_function!` runs a calculation and stores its result; `section` runs an isolated AppDaemon-style section.
"""

# =============================================================================
# MODULE StepBase
# =============================================================================

module StepBase

# =============================================================================
# IMPORTS
# =============================================================================

# =============================================================================
# EXPORTS
# =============================================================================

export StopType, PipelineStop, PipelineState, AbstractStep, apply_function!, section

# =============================================================================
# TYPES
# =============================================================================

"""Common interface for pipeline steps."""
abstract type AbstractStep end

"""
How one pipeline run ended. `OK` is a normal end; `SOFT`, `SILENT` and `SPAWN` are deliberate stops and not failures
(`SILENT` is not logged; `SPAWN` means the rest of the work continues in a separate task that was started); `ERROR` is a failure.
"""
@enum StopType OK ERROR SOFT SILENT SPAWN

"""
Thrown by a step to end the current run with a classified stop type.

# Fields
- `msg::String`: Stop message.
- `stoptype::StopType`: How the run ends.
"""
struct PipelineStop <: Exception
    msg::String
    stoptype::StopType
end

"""Display a pipeline stop with its classification and message."""
Base.showerror(io::IO, e::PipelineStop) =
    print(io, "PipelineStop(", e.stoptype, "): ", e.msg)

"""
State of one pipeline run, passed from step to step.

# Fields
- `data::Any`: Value passed from step to step.
- `buffer::Any`: Input of steps that parse sequentially.
- `bufferpos::Int`: 1-based position in `buffer`.
- `vars::Dict{Symbol,Any}`: Named values kept between the steps of one run.
- `trig::String`: Trigger name used in stop messages.
- `stop::StopType`: How the last caught section ended, see [`section`](@ref); `OK` at the start.
- `msg::String`: Message of that stop; empty when it ended `OK`.

# Arguments
- `data`: payload; a copy is made.

# Keywords
- `trig::AbstractString=""`: trigger name used in stop messages.
"""
mutable struct PipelineState
    data::Any
    buffer::Any
    bufferpos::Int
    vars::Dict{Symbol,Any}
    trig::String
    stop::StopType
    msg::String
end

PipelineState(data; trig::AbstractString = "") =
    PipelineState(deepcopy(data), nothing, 1, Dict{Symbol,Any}(), String(trig), OK, "")

# =============================================================================
# GENERAL STEPS
# =============================================================================

"""
    section(state; log=false, stop=nothing) do
        ...
    end

Run a callback as an isolated AppDaemon-style section. Expected stops and other exceptions are stored in `state.stop` and
`state.msg`; the exception does not escape, so the caller can continue with its next section.

# Arguments
- `state::PipelineState`: Callback state shared by the section.

# Keywords
- `log::Bool=false`: Log `ERROR` and `SOFT` results.
- `stop::Union{Nothing,StopType}=nothing`: Replace the stop type of a `PipelineStop`.
"""
function section(f::Function, state::PipelineState; log::Bool = false, stop::Union{Nothing,StopType} = nothing)
    state.stop, state.msg = OK, ""
    try
        f()
    catch e
        if e isa PipelineStop
            kind, msg = something(stop, e.stoptype), e.msg
        else
            kind, msg = ERROR, sprint(showerror, e)
        end
        state.stop, state.msg = kind, msg
        log && kind == ERROR && @error("$(state.trig): $msg")
        log && kind == SOFT && @info("$(state.trig): $msg")
    end
    return nothing
end

# A `PipelineStop` that escapes a callback ends it like `stop_callback`: logged by its type, without a stack trace. The bridge
# exists only when the engine core is loaded; the steps also run on their own, for example in tests.
let core = parentmodule(@__MODULE__)
    if isdefined(core, :HA_Core)
        ha = getfield(core, :HA_Core)
        kinds = Dict(OK => ha.StopOk, ERROR => ha.StopError, SOFT => ha.StopSoft, SILENT => ha.StopSilent, SPAWN => ha.StopSpawn)
        @eval $(ha).callback_stop(e::PipelineStop) = $(ha).CallbackStop($(kinds)[e.stoptype], e.msg)
    end
end

"""
    apply_function!(state, value, f, args...; skip_missing=true)

Apply `f` to `args` and store its result in `state.data`.

# Arguments
- `state::PipelineState`: Callback state to update.
- `value`: Current value, accepted for the common step signature.
- `f`: Calculation function.
- `args...`: Arguments passed to `f`.

# Keywords
- `skip_missing::Bool=true`: Store `nothing` and return when any argument is `nothing`.
"""
function apply_function!(state::PipelineState, value, f, args...; skip_missing::Bool = true)
    skip_missing && any(isnothing, args) && (state.data = nothing; return nothing)
    state.data = f(args...)
    return nothing
end

end # module StepBase
