"""
Retry delays that grow after every failure, shared by the communication modules.

A [`Backoff`](@ref) holds the policy and the number of consecutive failures. Each failed attempt asks [`next_delay!`](@ref)
for the wait before the next attempt: `initial`, `initial * factor`, ... up to `max`, with random `jitter` so that several
clients do not retry in step. A connection that stayed up long enough calls [`reset_backoff!`](@ref), so a link that
flaps keeps its long delay and a link that was stable starts again with the short one.

# Types
- `Backoff`: policy and failure counter.

# Functions
- `next_delay!`: count a failure and return the wait in seconds. `reset_backoff!`: forget the failures.
- `backoff_wait`: sleep the next delay in short slices, ending early when the caller stops.

The nested module `HA_Core.BackoffUtil`; `HA_Core` does not re-export it, so call `HA_Core.BackoffUtil.<name>`.
"""
module BackoffUtil

export Backoff, next_delay!, reset_backoff!, backoff_wait

# =============================================================================
# BACKOFF
# =============================================================================

"""
Exponential retry delay with a cap and jitter.

# Fields
- `initial::Float64`: first delay in seconds.
- `factor::Float64`: multiplier per consecutive failure.
- `max::Float64`: largest delay in seconds, before jitter.
- `jitter::Float64`: random spread as a fraction of the delay, `0.2` is plus or minus 20 percent.
- `failures::Int`: consecutive failures since the last reset.
"""
mutable struct Backoff
    initial::Float64
    factor::Float64
    max::Float64
    jitter::Float64
    failures::Int
end

"""
Create a backoff policy.

# Keywords
- `initial::Real`: first delay in seconds, default `1`.
- `factor::Real`: multiplier per failure, at least `1`, default `2`.
- `max::Real`: largest delay in seconds, not below `initial`, default `60`.
- `jitter::Real`: random spread between `0` and `1`, default `0.2`.
"""
function Backoff(; initial::Real = 1.0, factor::Real = 2.0, max::Real = 60.0, jitter::Real = 0.2)
    initial > 0 || throw(ArgumentError("backoff initial must be above 0"))
    factor >= 1 || throw(ArgumentError("backoff factor must be at least 1"))
    max >= initial || throw(ArgumentError("backoff max must not be below initial"))
    0 <= jitter <= 1 || throw(ArgumentError("backoff jitter must be between 0 and 1"))
    return Backoff(Float64(initial), Float64(factor), Float64(max), Float64(jitter), 0)
end

"""
Count a failure and return the seconds to wait before the next attempt.

# Arguments
- `b::Backoff`: policy and failure counter.
"""
function next_delay!(b::Backoff)
    base = min(b.initial * b.factor^b.failures, b.max)
    b.failures += 1
    return base * (1 + b.jitter * (2rand() - 1))
end

"Forget the failures so the next delay is `initial` again."
function reset_backoff!(b::Backoff)
    b.failures = 0
    return nothing
end

"""
Sleep the next delay of `b` in slices of 0.1 s, so the wait ends as soon as `alive()` returns false.

# Arguments
- `b::Backoff`: policy and failure counter.
- `alive::Function`: returns false when the caller stops.

# Returns
- `Float64`: the delay that was chosen, in seconds.
"""
function backoff_wait(b::Backoff, alive::Function)
    delay = next_delay!(b)
    until = time() + delay
    while alive() && time() < until
        sleep(0.1)
    end
    return delay
end

end # module BackoffUtil
