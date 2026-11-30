"""
Statistical and filtering steps.

Each factory function builds a step object with its own state. Calling the step with a `PipelineState` runs it and replaces
`data` with the result, so the same step is used in a pipeline or in a `section`. Use one step per signal.

Differences from the Python version: time comes from the `clock` keyword (a function returning integer seconds, default
the system clock) instead of the app, `None` is `nothing`, and a step that needs an input stops with `stoptype` (default
`ERROR`) when `data` is `nothing`.

Steps:
- `totalise(; maxvalue)`: running total that rolls over at `maxvalue`.
- `rolling_average(; size, digits)`: average of the last `size` values.
- `aggregate_simple(; flow, interval, fixed, clock)`: sum, minimum and maximum per period.
- `aggregate_run(; size, stoptype)`: sum, minimum and maximum over the last `size` values.
- `difference(; size, stoptype)`: change of the moving average since the previous call.
- `derivate(; size, stoptype, clock)`: change of the moving average per second.
- `peak_detect_d(; v_size, d_size, stoptype)`: `1` at a maximum, `-1` at a minimum, else `0`.
- `outlier_detect_m(; size, factor, stoptype)`: `1` when a value exceeds the moving mean by `factor` times, else `0`.
- `outlier_detect_z(; size, threshold, influence, epsilon, stoptype)`: `1` or `-1` for a z-score outlier, else `0`.
- `merge_signals(; init_value, do_or, invert_out)`: merges digital signals that arrive separately into one `Bool`.
- `predict(; flow, interval, fixed, clock)`: estimate of the end-of-period result.
- `analog_threshold(; limit_min, limit_max, hyst_min, hyst_max, ...)`: analog value to `Bool` with hysteresis and glitch suppression.
- `digital_filter(; t_wait2on, t_wait2off, t_glitch2on, t_glitch2off, ...)`: glitch suppression and minimum on/off times for a `Bool`.
- `time_limiter(; interval, fixed, blind, stoptype, clock)`: passes at most one value per interval.
- `time_limiter_hyst(; interval, hyst, fixed, stoptype, clock)`: like `time_limiter`, also passes a value that changes by more than `hyst`.
"""

# =============================================================================
# MODULE StepStat
# =============================================================================

module StepStat

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase: ERROR, PipelineStop, PipelineState, StopType, SILENT

# =============================================================================
# EXPORTS
# =============================================================================

export totalise,
    rolling_average, aggregate_simple, aggregate_run, difference, derivate, peak_detect_d
export outlier_detect_m,
    outlier_detect_z, merge_signals, predict, analog_threshold, digital_filter
export time_limiter, time_limiter_hyst
export Totalise,
    RollingAverage, AggregateSimple, AggregateRun, Difference, Derivate, PeakDetectD
export OutlierDetectM,
    OutlierDetectZ, Merge, Predict, Switch, AnalogThreshold, DigitalFilter
export TimeLimiter, TimeLimiterHyst

# =============================================================================
# HELPERS
# =============================================================================

"Current time in whole seconds; the default `clock` of the time based steps."
now_tstamp() = floor(Int, time())

"Start of the period containing `tstamp`: aligned to multiples of `interval` when `fixed`, else `tstamp` itself."
period_start(tstamp::Integer, interval::Integer, fixed::Bool) =
    fixed && interval > 0 ? (tstamp ÷ interval) * interval : tstamp

# =============================================================================
# STEPS
# =============================================================================

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Totalise
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Running total that rolls over at `maxvalue`. Built by [`totalise`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `maxvalue::Float64`: total at which it rolls over.
- `sum::Float64`: running total.
"""
mutable struct Totalise
    input::Float64
    maxvalue::Float64
    sum::Float64
end

"""
Add every value to a running total. When the total passes `maxvalue` it rolls over: the overshoot is kept.
The total is only kept inside the step.

# Arguments
- `value::Real=NaN`: eventual value, if NaN the step will use `state.data` instead.
- `maxvalue::Real=9007199254740990`: total at which it rolls over.

"""
totalise(; value::Real = NaN, maxvalue::Real = 9007199254740990) =
    Totalise(value, maxvalue, 0.0)

function (self::Totalise)(state::PipelineState)
    x = isnan(self.input) ? state.data : self.input
    if x !== nothing
        self.sum += x
        self.sum > self.maxvalue && (self.sum -= self.maxvalue)
    end
    state.data = self.sum
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Rolling average
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Moving average over a window of values. Built by [`rolling_average`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: values in the window.
- `digits::Int`: decimals of the result.
- `pos::Int`: next index of `values` to overwrite.
- `sum::Float64`: sum of the window.
"""
mutable struct RollingAverage
    input::Float64
    values::Vector{Float64}
    digits::Int
    pos::Int
    sum::Float64
end

"""
Replace `data` by the average of the last `size` values, rounded to `digits` decimals.
The window starts filled with zeros, so the first `size` results are biased towards zero.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `size::Integer`: number of values in the window.
- `digits::Integer`: decimals of the result.

# Returns
- a step that replaces `data` by the rolling average.
"""
rolling_average(; value::Real = NaN, size::Integer, digits::Integer) =
    RollingAverage(value, zeros(size), digits, 1, 0.0)

function (self::RollingAverage)(state::PipelineState)
    x = Float64(isnan(self.input) ? state.data : self.input)
    self.sum += x - self.values[self.pos]
    self.values[self.pos] = x
    self.pos = mod1(self.pos + 1, length(self.values))
    state.data = round(self.sum / length(self.values); digits = self.digits)
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Aggregation per period
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Sum, minimum and maximum per period. Built by [`aggregate_simple`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `flow::Bool`: divide each value by the seconds since the previous value.
- `interval::Int`: period length in seconds.
- `fixed::Bool`: periods start at multiples of `interval`.
- `clock::Function`: returns the current time in whole seconds.
- `ts_prev::Int`: start of the current period.
- `ts_calc::Int`: time of the previous value, used by `flow`.
- `sum::Float64`: sum in the current period.
- `min::Float64`: minimum in the current period; `NaN` while empty.
- `max::Float64`: maximum in the current period; `NaN` while empty.
- `count::Int`: values in the current period.
"""
mutable struct AggregateSimple
    input::Float64
    flow::Bool
    interval::Int
    fixed::Bool
    clock::Function
    ts_prev::Int
    ts_calc::Int
    sum::Float64
    min::Float64
    max::Float64
    count::Int
end

"""
Replace `data` by the sum, minimum and maximum of the values in the current period; a new period resets them.
`min` and `max` are `NaN` until the period has a value.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `flow::Bool=false`: divide each value by the seconds since the previous value.
- `interval::Integer=0`: period length in seconds.
- `fixed::Bool=true`: start periods at multiples of `interval`.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the tuple `(sum, min, max)`.
"""
aggregate_simple(;
    value::Real = NaN,
    flow::Bool = false,
    interval::Integer = 0,
    fixed::Bool = true,
    clock::Function = now_tstamp,
) = AggregateSimple(value, flow, interval, fixed, clock, 0, 0, 0.0, NaN, NaN, 0)

function (self::AggregateSimple)(state::PipelineState)
    tstamp = self.clock()
    if tstamp - self.ts_prev >= self.interval
        self.ts_prev = period_start(tstamp, self.interval, self.fixed)
        self.sum = 0.0
        self.min = NaN
        self.max = NaN
        self.count = 0
    end
    x = isnan(self.input) ? state.data : self.input
    if x !== nothing
        v = Float64(x)
        if self.flow
            delta = tstamp - self.ts_calc
            self.ts_calc = tstamp
            self.sum += delta > 0 ? v / delta : v
        else
            self.sum += v
        end
        if self.count == 0
            self.min = v
            self.max = v
        else
            v < self.min && (self.min = v)
            v > self.max && (self.max = v)
        end
        self.count += 1
    end
    state.data = (self.sum, self.min, self.max)
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Aggregation per period
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Sum, minimum and maximum over a sliding window. Built by [`aggregate_run`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: values in the window.
- `stoptype::StopType`: stop type when there is no input.
- `pos::Int`: next index of `values` to overwrite.
- `sum::Float64`: sum of the window.
- `min::Float64`: minimum of the window.
- `max::Float64`: maximum of the window.
- `count::Int`: values stored so far, up to the window size.
"""
mutable struct AggregateRun
    input::Float64
    values::Vector{Float64}
    stoptype::StopType
    pos::Int
    sum::Float64
    min::Float64
    max::Float64
    count::Int
end

"""
Aggregate the last `size` values. Stops with `stoptype` when there is no value.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `size::Integer=1`: number of values in the window.
- `stoptype::StopType=ERROR`: stop type when there is no input.

# Returns
- a step that replaces `data` by the tuple `(sum, min, max)` over the window.
"""
aggregate_run(; value::Real = NaN, size::Integer = 1, stoptype::StopType = ERROR) =
    AggregateRun(value, zeros(size), stoptype, 1, 0.0, 0.0, 0.0, 0)

function (self::AggregateRun)(state::PipelineState; stoptype::StopType = self.stoptype)
    x = isnan(self.input) ? state.data : self.input
    x === nothing && throw(PipelineStop("Aggregate has no input value", stoptype))
    new = Float64(x)
    if self.count < length(self.values)
        self.sum += new
        self.values[self.pos] = new
        self.count += 1
        window = view(self.values, 1:self.count)
    else
        self.sum += new - self.values[self.pos]
        self.values[self.pos] = new
        window = self.values
    end
    self.min, self.max = extrema(window)
    self.pos = mod1(self.pos + 1, length(self.values))
    state.data = (self.sum, self.min, self.max)
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Difference
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Change of the moving average since the previous call. Built by [`difference`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: values in the window.
- `stoptype::StopType`: stop type when there is no input.
- `pos::Int`: next index of `values` to overwrite.
- `sum::Float64`: sum of the window.
- `avg_prev::Float64`: moving average at the previous call.
"""
mutable struct Difference
    input::Float64
    values::Vector{Float64}
    stoptype::StopType
    pos::Int
    sum::Float64
    avg_prev::Float64
end

"""
Change of the average of the last `size` values since the previous call. This is not a true derivative because the
time between values may differ. Stops with `stoptype` when there is no value.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `size::Integer=2`: number of values averaged.
- `stoptype::StopType=ERROR`: stop type when there is no input.

# Returns
- a step that replaces `data` by the change of the average.
"""
difference(; value::Real = NaN, size::Integer = 2, stoptype::StopType = ERROR) =
    Difference(value, zeros(size), stoptype, 1, 0.0, 0.0)

function (self::Difference)(state::PipelineState; stoptype::StopType = self.stoptype)
    x = isnan(self.input) ? state.data : self.input
    x === nothing && throw(PipelineStop("Difference has no input value", stoptype))
    new = Float64(x)
    self.sum += new - self.values[self.pos]
    self.values[self.pos] = new
    self.pos = mod1(self.pos + 1, length(self.values))
    avg = self.sum / length(self.values)
    state.data = avg - self.avg_prev
    self.avg_prev = avg
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Derivative
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Change of the moving average per second. Built by [`derivate`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: values in the window.
- `stoptype::StopType`: stop type when there is no input.
- `clock::Function`: returns the current time in whole seconds.
- `pos::Int`: next index of `values` to overwrite.
- `sum::Float64`: sum of the window.
- `avg_prev::Float64`: moving average at the previous call.
- `ts_prev::Int`: time of the previous call.
"""
mutable struct Derivate
    input::Float64
    values::Vector{Float64}
    stoptype::StopType
    clock::Function
    pos::Int
    sum::Float64
    avg_prev::Float64
    ts_prev::Int
end

"""
Like [`difference`](@ref), divided by the seconds since the previous call. Use `size=1` for a true derivative.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `size::Integer=2`: number of values averaged.
- `stoptype::StopType=ERROR`: stop type when there is no input.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the change of the average per second.
"""
derivate(;
    value::Real = NaN,
    size::Integer = 2,
    stoptype::StopType = ERROR,
    clock::Function = now_tstamp,
) = Derivate(value, zeros(size), stoptype, clock, 1, 0.0, 0.0, 0)

function (self::Derivate)(state::PipelineState; stoptype::StopType = self.stoptype)
    x = isnan(self.input) ? state.data : self.input
    x === nothing && throw(PipelineStop("Derivative has no input value", stoptype))
    tstamp = self.clock()
    new = Float64(x)
    self.sum += new - self.values[self.pos]
    self.values[self.pos] = new
    self.pos = mod1(self.pos + 1, length(self.values))
    avg = self.sum / length(self.values)
    result = avg - self.avg_prev
    delta = tstamp - self.ts_prev
    delta > 0 && (result /= delta)
    self.avg_prev = avg
    self.ts_prev = tstamp
    state.data = result
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Peak detection
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Peak detector over smoothed values and their derivative. Built by [`peak_detect_d`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: smoothing window of the values.
- `deriv::Vector{Float64}`: smoothing window of the derivative.
- `stoptype::StopType`: stop type when there is no input.
- `v_pos::Int`: next index of `values` to overwrite.
- `d_pos::Int`: next index of `deriv` to overwrite.
- `v_sum::Float64`: sum of `values`.
- `d_sum::Float64`: sum of `deriv`.
- `v_sum_prev::Float64`: `v_sum` at the previous call.
- `d_sum_prev::Float64`: `d_sum` at the previous call.
"""
mutable struct PeakDetectD
    input::Float64
    values::Vector{Float64}
    deriv::Vector{Float64}
    stoptype::StopType
    v_pos::Int
    d_pos::Int
    v_sum::Float64
    d_sum::Float64
    v_sum_prev::Float64
    d_sum_prev::Float64
end

"""
Detect peaks from the sign change of the smoothed derivative. Stops with `stoptype` when there is no value.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `v_size::Integer=2`: number of values used to smooth the signal.
- `d_size::Integer=2`: number of values used to smooth the derivative.
- `stoptype::StopType=ERROR`: stop type when there is no input.

# Returns
- a step that replaces `data` by `1` (maximum), `-1` (minimum) or `0`.
"""
peak_detect_d(;
    value::Real = NaN,
    v_size::Integer = 2,
    d_size::Integer = 2,
    stoptype::StopType = ERROR,
) = PeakDetectD(value, zeros(v_size), zeros(d_size), stoptype, 1, 1, 0.0, 0.0, 0.0, 0.0)

function (self::PeakDetectD)(state::PipelineState; stoptype::StopType = self.stoptype)
    x = isnan(self.input) ? state.data : self.input
    x === nothing && throw(PipelineStop("Peak detector has no input value", stoptype))
    new = Float64(x)
    self.v_sum += new - self.values[self.v_pos]
    self.values[self.v_pos] = new
    self.v_pos = mod1(self.v_pos + 1, length(self.values))
    deriv = self.v_sum - self.v_sum_prev
    self.d_sum += deriv - self.deriv[self.d_pos]
    self.deriv[self.d_pos] = deriv
    self.d_pos = mod1(self.d_pos + 1, length(self.deriv))
    state.data =
        self.d_sum_prev > 0 && self.d_sum < 0 ? 1 :
        self.d_sum_prev < 0 && self.d_sum > 0 ? -1 : 0
    self.v_sum_prev = self.v_sum
    self.d_sum_prev = self.d_sum
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Outlier detection by moving mean
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Outlier detector against a moving mean. Built by [`outlier_detect_m`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: values in the window.
- `factor::Float64`: allowed deviation relative to the mean.
- `stoptype::StopType`: stop type when there is no input.
- `pos::Int`: next index of `values` to overwrite.
"""
mutable struct OutlierDetectM
    input::Float64
    values::Vector{Float64}
    factor::Float64
    stoptype::StopType
    pos::Int
end

"""
Flag a value that lies more than `factor` times the moving mean above that mean. Stops with `stoptype` when there is
no value.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `size::Integer=20`: number of values in the moving mean.
- `factor::Real=3.5`: allowed deviation relative to the mean.
- `stoptype::StopType=ERROR`: stop type when there is no input.

# Returns
- a step that replaces `data` by `1` (outlier) or `0`.
"""
outlier_detect_m(;
    value::Real = NaN,
    size::Integer = 20,
    factor::Real = 3.5,
    stoptype::StopType = ERROR,
) = OutlierDetectM(value, zeros(size), factor, stoptype, 1)

function (self::OutlierDetectM)(state::PipelineState; stoptype::StopType = self.stoptype)
    x = isnan(self.input) ? state.data : self.input
    x === nothing &&
        throw(PipelineStop("Moving outlier detector has no input value", stoptype))
    value = Float64(x)
    mean = sum(self.values) / length(self.values)
    self.values[self.pos] = value
    self.pos = mod1(self.pos + 1, length(self.values))
    state.data = value - mean > self.factor * mean ? 1 : 0
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Outlier detection by z-score
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Outlier detector with a rolling z-score. Built by [`outlier_detect_z`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `values::Vector{Float64}`: values in the window, outliers damped by `influence`.
- `threshold::Float64`: standard deviations that make an outlier.
- `influence::Float64`: weight (0..1) of an outlier in the window.
- `epsilon::Float64`: smallest standard deviation used.
- `stoptype::StopType`: stop type when there is no input.
- `pos::Int`: next index of `values` to overwrite.
"""
mutable struct OutlierDetectZ
    input::Float64
    values::Vector{Float64}
    threshold::Float64
    influence::Float64
    epsilon::Float64
    stoptype::StopType
    pos::Int
end

"""
Detect outliers with a rolling z-score over the last `size` values (after the smoothed z-score algorithm of
https://github.com/crux/smoothed-z-score). An outlier enters the window weighted by `influence`. Stops with
`stoptype` when there is no value.

The Python version used `sqrt(value - mean)` as deviation and `-threshold` for the low limit; here the standard
deviation of the window is used for both.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `size::Integer=20`: number of values in the window.
- `threshold::Real=3.5`: number of standard deviations that makes an outlier.
- `influence::Real=0.5`: weight (0..1) of an outlier in the window.
- `epsilon::Real=0.001`: smallest standard deviation used.
- `stoptype::StopType=ERROR`: stop type when there is no input.

# Returns
- a step that replaces `data` by `1` (high), `-1` (low) or `0`.
"""
outlier_detect_z(;
    value::Real = NaN,
    size::Integer = 20,
    threshold::Real = 3.5,
    influence::Real = 0.5,
    epsilon::Real = 0.001,
    stoptype::StopType = ERROR,
) = OutlierDetectZ(value, zeros(size), threshold, influence, epsilon, stoptype, 1)

function (self::OutlierDetectZ)(state::PipelineState; stoptype::StopType = self.stoptype)
    x = isnan(self.input) ? state.data : self.input
    x === nothing &&
        throw(PipelineStop("Z-score outlier detector has no input value", stoptype))
    value = Float64(x)
    n = length(self.values)
    mean = sum(self.values) / n
    std = max(sqrt(sum(abs2, self.values .- mean) / n), self.epsilon)
    deviation = value - mean
    damped = self.influence * value + (1.0 - self.influence) * mean
    if deviation > self.threshold * std
        self.values[self.pos] = damped
        state.data = 1
    elseif deviation < -self.threshold * std
        self.values[self.pos] = damped
        state.data = -1
    else
        self.values[self.pos] = value
        state.data = 0
    end
    self.pos = mod1(self.pos + 1, n)
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Merge
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Latest value per signal name, combined into one `Bool`. Built by [`merge_signals`](@ref).

# Fields
- `values::Dict{String, Any}`: latest value of every signal name.
- `do_or::Bool`: OR the values instead of AND.
- `invert_out::Bool`: invert the result.
- `out::Bool`: last merged result.
"""
mutable struct Merge
    values::Dict{String,Any}
    do_or::Bool
    invert_out::Bool
    out::Bool
end

"""
Merge digital signals that do not arrive together. `data` is a `Dict` with updates; the latest value of every name is
kept. Only `true` counts as on. Without `data` the previous result is returned.

# Arguments
- `init_value::AbstractDict=Dict()`: initial value per signal name.
- `do_or::Bool=false`: OR the values instead of AND.
- `invert_out::Bool=false`: invert the result.

# Returns
- a step that replaces `data` by the merged `Bool`.
"""
merge_signals(;
    init_value::AbstractDict = Dict{String,Any}(),
    do_or::Bool = false,
    invert_out::Bool = false,
) = Merge(
    Dict{String,Any}(string(k) => v for (k, v) in init_value),
    do_or,
    invert_out,
    false,
)

function (self::Merge)(state::PipelineState)
    if state.data !== nothing
        for (k, v) in state.data
            self.values[string(k)] = v
        end
        on(v) = v === true
        self.out = self.do_or ? any(on, values(self.values)) : all(on, values(self.values))
        self.invert_out && (self.out = !self.out)
    end
    state.data = self.out
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Predict by end-of-period estimate
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
End-of-period estimate state. Built by [`predict`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `flow::Bool`: the last value is divided by the seconds since the previous call.
- `interval::Int`: period length in seconds.
- `fixed::Bool`: periods start at multiples of `interval`.
- `clock::Function`: returns the current time in whole seconds.
- `value::Float64`: last value, per second when `flow`.
- `ts_prev::Int`: start of the current period.
- `ts_calc::Int`: time of the previous call.
- `ts_fixed::Int`: start of the period last begun.
- `sum::Float64`: sum of the values in the current period.
- `result::Float64`: last estimate.
"""
mutable struct Predict
    input::Float64
    flow::Bool
    interval::Int
    fixed::Bool
    clock::Function
    value::Float64
    ts_prev::Int
    ts_calc::Int
    ts_fixed::Int
    sum::Float64
    result::Float64
end

"""
Sum the values and estimate the end-of-period result: the sum plus the last value times `interval`.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `flow::Bool=false`: divide the last value by the seconds since the previous call.
- `interval::Integer=0`: period length in seconds.
- `fixed::Bool=true`: start periods at multiples of `interval`.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the estimate.
"""
predict(;
    value::Real = NaN,
    flow::Bool = false,
    interval::Integer = 0,
    fixed::Bool = true,
    clock::Function = now_tstamp,
) = Predict(value, flow, interval, fixed, clock, 0.0, 0, 0, 0, 0.0, 0.0)

function (self::Predict)(state::PipelineState)
    tstamp = self.clock()
    delta = tstamp - self.ts_calc
    x = isnan(self.input) ? state.data : self.input
    if x !== nothing
        v = Float64(x)
        self.value = self.flow && delta > 0 ? v / delta : v
        self.sum += v
    end
    if tstamp - self.ts_prev < self.interval
        tstamp - self.ts_prev > 0 && (self.result = self.sum + self.value * self.interval)
    else
        self.ts_prev = tstamp
        self.ts_fixed = period_start(tstamp, self.interval, self.fixed)
    end
    self.ts_calc = tstamp
    state.data = self.result
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Threshold and digital filter
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Shared on/off switching with minimum wait times and glitch suppression.
"""
Shared on/off state with minimum wait times and glitch suppression. Used by [`analog_threshold`](@ref) and [`digital_filter`](@ref).

# Fields
- `t_wait2on::Int`: seconds after a change before turning on.
- `t_wait2off::Int`: seconds after a change before turning off.
- `t_glitch2on::Int`: seconds a turn-on condition must last.
- `t_glitch2off::Int`: seconds a turn-off condition must last.
- `out::Bool`: current output.
- `ts_wait::Int`: time of the last change.
- `ts_glitch::Int`: time the current turn condition started.
- `glitch::Bool`: a turn condition is pending.
"""
mutable struct Switch
    t_wait2on::Int
    t_wait2off::Int
    t_glitch2on::Int
    t_glitch2off::Int
    out::Bool
    ts_wait::Int
    ts_glitch::Int
    glitch::Bool
end

Switch(t_wait2on, t_wait2off, t_glitch2on, t_glitch2off, out_init) =
    Switch(t_wait2on, t_wait2off, t_glitch2on, t_glitch2off, out_init, 0, 0, false)

# Switch to the other state once `trigger` has held for the glitch time and the wait time has passed.
function update!(sw::Switch, trigger::Bool, tstamp::Integer)
    t_wait, t_glitch =
        sw.out ? (sw.t_wait2off, sw.t_glitch2off) : (sw.t_wait2on, sw.t_glitch2on)
    tstamp - sw.ts_wait >= t_wait || return sw.out
    if !sw.glitch
        if trigger
            sw.glitch = true
            sw.ts_glitch = tstamp
        end
    elseif trigger
        if tstamp - sw.ts_glitch >= t_glitch
            sw.out = !sw.out
            sw.ts_wait = tstamp
            sw.glitch = false
        end
    else
        sw.glitch = false
    end
    return sw.out
end

"""
Analog to `Bool` state with hysteresis. Built by [`analog_threshold`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `limit_min::Float64`: lowest accepted value.
- `limit_max::Float64`: highest accepted value.
- `limit_clamp::Bool`: clamp out-of-range values instead of ignoring them.
- `hyst_min::Float64`: value at or below which the output turns off.
- `hyst_max::Float64`: value at or above which the output turns on.
- `out_invert::Bool`: invert the output logic.
- `clock::Function`: returns the current time in whole seconds.
- `switch::Switch`: on/off state with wait and glitch times.
- `value::Float64`: last accepted value.
"""
mutable struct AnalogThreshold
    input::Float64
    limit_min::Float64
    limit_max::Float64
    limit_clamp::Bool
    hyst_min::Float64
    hyst_max::Float64
    out_invert::Bool
    clock::Function
    switch::Switch
    value::Float64
end

"""
Convert an analog value to a `Bool` with hysteresis. A value outside `limit_min..limit_max` is clamped, or with
`limit_clamp=false` ignored (the last accepted value is used). The output turns on at `hyst_max` and off at `hyst_min`
(swapped with `out_invert`). A change only counts when it lasts the glitch time, and not sooner than the wait time
after the previous change.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `limit_min::Real=0`: lowest accepted value.
- `limit_max::Real=9999`: highest accepted value.
- `limit_clamp::Bool=true`: clamp out-of-range values instead of ignoring them.
- `hyst_min::Real=90`: value at or below which the output turns off.
- `hyst_max::Real=110`: value at or above which the output turns on.
- `t_wait2on::Integer=120`: minimum seconds after a change before turning on.
- `t_wait2off::Integer=120`: minimum seconds after a change before turning off.
- `t_glitch2on::Integer=10`: seconds a turn-on condition must last.
- `t_glitch2off::Integer=10`: seconds a turn-off condition must last.
- `out_invert::Bool=false`: invert the output logic.
- `out_init::Bool=false`: initial output.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the output `Bool`.
"""
function analog_threshold(;
    value::Real = NaN,
    limit_min::Real = 0,
    limit_max::Real = 9999,
    limit_clamp::Bool = true,
    hyst_min::Real = 90,
    hyst_max::Real = 110,
    t_wait2on::Integer = 120,
    t_wait2off::Integer = 120,
    t_glitch2on::Integer = 10,
    t_glitch2off::Integer = 10,
    out_invert::Bool = false,
    out_init::Bool = false,
    clock::Function = now_tstamp,
)
    return AnalogThreshold(
        value,
        limit_min,
        limit_max,
        limit_clamp,
        hyst_min,
        hyst_max,
        out_invert,
        clock,
        Switch(t_wait2on, t_wait2off, t_glitch2on, t_glitch2off, out_init),
        0.0,
    )
end

function (self::AnalogThreshold)(state::PipelineState)
    tstamp = self.clock()
    x = isnan(self.input) ? state.data : self.input
    if x !== nothing
        v = Float64(x)
        if self.limit_min <= v <= self.limit_max
            self.value = v
        elseif self.limit_clamp
            self.value = v < self.limit_min ? self.limit_min : self.limit_max
        end
    end
    low = self.value <= self.hyst_min
    high = self.value >= self.hyst_max
    # Turning off needs the low side (high when inverted), turning on the opposite.
    trigger =
        self.switch.out ? (self.out_invert ? high : low) : (self.out_invert ? low : high)
    state.data = update!(self.switch, trigger, tstamp)
    return nothing
end

"""
Glitch-suppressed `Bool` filter state. Built by [`digital_filter`](@ref).

# Fields
- `out_invert::Bool`: invert the output logic.
- `clock::Function`: returns the current time in whole seconds.
- `switch::Switch`: on/off state with wait and glitch times.
"""
mutable struct DigitalFilter
    out_invert::Bool
    clock::Function
    switch::Switch
end

"""
Like [`analog_threshold`](@ref) for a `Bool` input: glitch suppression and minimum on/off times, optionally inverted.

# Arguments
- `t_wait2on::Integer=120`: minimum seconds after a change before turning on.
- `t_wait2off::Integer=120`: minimum seconds after a change before turning off.
- `t_glitch2on::Integer=10`: seconds a turn-on condition must last.
- `t_glitch2off::Integer=10`: seconds a turn-off condition must last.
- `out_invert::Bool=false`: invert the output logic.
- `out_init::Bool=false`: initial output.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the filtered `Bool`.
"""
digital_filter(;
    t_wait2on::Integer = 120,
    t_wait2off::Integer = 120,
    t_glitch2on::Integer = 10,
    t_glitch2off::Integer = 10,
    out_invert::Bool = false,
    out_init::Bool = false,
    clock::Function = now_tstamp,
) = DigitalFilter(
    out_invert,
    clock,
    Switch(t_wait2on, t_wait2off, t_glitch2on, t_glitch2off, out_init),
)

function (self::DigitalFilter)(state::PipelineState)
    value = state.data === true || (state.data isa Real && !iszero(state.data))
    # The input must be the opposite of the current output (after inversion) to count as a change.
    trigger =
        self.switch.out ? (self.out_invert ? value : !value) :
        (self.out_invert ? !value : value)
    state.data = update!(self.switch, trigger, self.clock())
    return nothing
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Time limiter
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Output rate limiter state. Built by [`time_limiter`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `interval::Int`: minimum seconds between passed values.
- `fixed::Bool`: periods start at multiples of `interval`.
- `blind::Bool`: ignore value changes.
- `stoptype::StopType`: stop type for a suppressed value.
- `clock::Function`: returns the current time in whole seconds.
- `ts_prev::Int`: start of the period of the last passed value.
- `result::Float64`: latest value.
"""
mutable struct TimeLimiter
    input::Float64
    interval::Int
    fixed::Bool
    blind::Bool
    stoptype::StopType
    clock::Function
    ts_prev::Int
    result::Float64
end

"""
Limit the output rate. The latest value is kept and passed on once per interval, and also when it changes unless
`blind`. Other values stop the run with `stoptype`.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `interval::Integer=0`: minimum seconds between passed values.
- `fixed::Bool=true`: start periods at multiples of `interval`, else at the moment of the event.
- `blind::Bool=false`: ignore value changes.
- `stoptype::StopType=SILENT`: stop type for a suppressed value.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the latest value as `Float64`.
"""
time_limiter(;
    value::Real = NaN,
    interval::Integer = 0,
    fixed::Bool = true,
    blind::Bool = false,
    stoptype::StopType = SILENT,
    clock::Function = now_tstamp,
) = TimeLimiter(value, interval, fixed, blind, stoptype, clock, 0, 0.0)

function (self::TimeLimiter)(state::PipelineState; stoptype::StopType = self.stoptype)
    tstamp = self.clock()
    prev = self.result
    x = isnan(self.input) ? state.data : self.input
    x !== nothing && (self.result = Float64(x))
    if (!self.blind && self.result != prev) || tstamp - self.ts_prev >= self.interval
        self.ts_prev = period_start(tstamp, self.interval, self.fixed)
        state.data = self.result
        return nothing
    end
    throw(PipelineStop("Time limiter suppressed value", stoptype))
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# Time limiter with hysteresis
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"""
Output rate limiter with hysteresis state. Built by [`time_limiter_hyst`](@ref).

# Fields
- `input::Float64`: fixed input; `NaN` means use `data`.
- `interval::Int`: minimum seconds between passed values.
- `hyst::Float64`: change that passes a value before the interval ends.
- `fixed::Bool`: periods start at multiples of `interval`.
- `stoptype::StopType`: stop type for a suppressed value.
- `clock::Function`: returns the current time in whole seconds.
- `value_prev::Float64`: last passed value.
- `ts_prev::Int`: start of the period of the last passed value.
- `result::Float64`: latest value.
"""
mutable struct TimeLimiterHyst
    input::Float64
    interval::Int
    hyst::Float64
    fixed::Bool
    stoptype::StopType
    clock::Function
    value_prev::Float64
    ts_prev::Int
    result::Float64
end

"""
Like [`time_limiter`](@ref), but a value is also passed on when it differs more than `hyst` from the last value that
was passed on.

# Arguments
- `value::Real=NaN`: fixed input; when `NaN` the step uses `data` instead.
- `interval::Integer=0`: minimum seconds between passed values.
- `hyst::Real=0`: change that passes a value before the interval ends.
- `fixed::Bool=true`: start periods at multiples of `interval`, else at the moment of the event.
- `stoptype::StopType=SILENT`: stop type for a suppressed value.
- `clock::Function=now_tstamp`: returns the current time in whole seconds.

# Returns
- a step that replaces `data` by the latest value as `Float64`.
"""
time_limiter_hyst(;
    value::Real = NaN,
    interval::Integer = 0,
    hyst::Real = 0,
    fixed::Bool = true,
    stoptype::StopType = SILENT,
    clock::Function = now_tstamp,
) = TimeLimiterHyst(value, interval, hyst, fixed, stoptype, clock, 0.0, 0, 0.0)

function (self::TimeLimiterHyst)(state::PipelineState; stoptype::StopType = self.stoptype)
    tstamp = self.clock()
    x = isnan(self.input) ? state.data : self.input
    x !== nothing && (self.result = Float64(x))
    if abs(self.result - self.value_prev) > self.hyst ||
       tstamp - self.ts_prev >= self.interval
        self.ts_prev = period_start(tstamp, self.interval, self.fixed)
        self.value_prev = self.result
        state.data = self.result
        return nothing
    end
    throw(PipelineStop("Hysteresis time limiter suppressed value", stoptype))
end

end # module StepStat
