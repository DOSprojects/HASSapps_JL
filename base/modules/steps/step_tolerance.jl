"""
Tolerance gate for noisy measurements.

A sensor that sometimes reports a spike should not update Home Assistant with it. `in_tolerance(; tolerance)` returns a step that passes a value on only when it lies within `tolerance` of the previous value, and otherwise ends the run with the chosen stop type (`SILENT` by default).

Contents:
- `StepTolerance`: the state of one gate (tolerance, stop type, reference value, confirmed flag); the object itself is the step.
- `in_tolerance`: builds a gate. `tolerance == 0` turns it off.

Each gate has its own state, so use one gate per signal. Until a first value has passed, every rejected value becomes the new reference, so the gate cannot lock onto a wrong first value.
"""

# =============================================================================
# MODULE StepTolerance
# =============================================================================

module StepTolerance

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase: AbstractStep, PipelineStop, PipelineState, StopType, SILENT

# =============================================================================
# EXPORTS
# =============================================================================

export StepTolerance, in_tolerance

# =============================================================================
# TOLERANCE STEP
# =============================================================================

"""
Step state of `in_tolerance`; the returned object is the step.

# Fields
- `input::Float64`: fixed input; when `NaN` the step uses `data` instead.
- `tolerance::Float64`: Allowed distance from the previous value; 0 = off.
- `stoptype::StopType`: Stop type for a rejected value.
- `value::Union{Nothing,Float64}`: Reference value.
- `confirmed::Bool`: A value has passed the gate.
"""
mutable struct StepTolerance <: AbstractStep
    input::Float64
    tolerance::Float64
    stoptype::StopType
    value::Union{Nothing,Float64}
    confirmed::Bool
end

"""
Pass a value on only when it lies within `tolerance` of the previous value, to suppress spikes. The first value is stored but not confirmed and stops the run. Until a value has been confirmed, every rejected value becomes the new reference. Each call returns a step with its own state, so use one per signal. `tolerance == 0` disables the gate.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `tolerance::Real`: allowed distance from the previous value; 0 turns the gate off.
- `stoptype::StopType=SILENT`: stop type for a rejected value.

# Returns
- a `StepTolerance` step.
"""
in_tolerance(; value::Real = NaN, tolerance::Real, stoptype::StopType = SILENT) = StepTolerance(value, tolerance, stoptype, nothing, false)

function (self::StepTolerance)(state::PipelineState; stoptype::StopType = self.stoptype)
    self.tolerance == 0 && return nothing
    value = isnan(self.input) ? state.data : self.input
    state.data = value
    prev = self.value
    if prev === nothing
        self.value = value
        self.confirmed = false
        throw(PipelineStop("First value for $(state.trig) stored but not confirmed: $value", stoptype))
    end
    if abs(value - prev) <= self.tolerance
        self.value = value
        self.confirmed = true
        return nothing
    end
    self.confirmed || (self.value = value)
    throw(PipelineStop("Value $value for $(state.trig) outside tolerance ($(self.tolerance)) from last value $prev", stoptype))
end

end # module StepTolerance
