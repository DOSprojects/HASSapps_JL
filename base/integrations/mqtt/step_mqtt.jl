"""
MQTT pipeline steps.

Steps for pipelines that publish to the MQTT broker. A step takes keyword arguments only, like the steps of the `Step*` modules:
`step(; topic, ..., state, stoptype = ERROR)`. A failed publish or invalid data ends the run with `stoptype`; use `StepBase.section` to isolate that.
Receiving needs no step: a message starts the handler of its topic, see [`Mqtt.add_topic!`](@ref).

Steps:
- `write_data`: publish the run `data` as text or bytes to a topic.
"""

# =============================================================================
# MODULE StepMqtt
# =============================================================================

module StepMqtt

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase
import ..publish

# =============================================================================
# EXPORTS
# =============================================================================

export write_data

# =============================================================================
# STEPS
# =============================================================================

"""
Publish `data` to `topic`. `data` is text or bytes; a number or `Bool` is sent as its text. The step fails when the client is not connected.

# Keywords
- `topic::AbstractString`: topic to publish to; wildcards are not allowed.
- `retain::Bool=false`: ask the broker to keep the message.
- `qos::Integer=0`: quality of service, 0, 1 or 2.
- `state::StepBase.PipelineState`: the run state, `data` is published.
- `stoptype::StepBase.StopType=ERROR`: stop type when `data` cannot be published or the publish fails.
"""
function write_data(; topic::AbstractString, retain::Bool = false, qos::Integer = 0, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    data = state.data
    payload = data isa Union{AbstractString,Vector{UInt8}} ? data : data isa Union{Number,Bool} ? string(data) : nothing
    payload === nothing && throw(StepBase.PipelineStop("write_data needs text, bytes, a number or a Bool, got $(repr(data))", stoptype))
    try
        publish(topic, payload; retain, qos)
    catch e
        e isa ErrorException || rethrow()
        throw(StepBase.PipelineStop("MQTT publish to $topic failed: $(e.msg)", stoptype))
    end
    return nothing
end

end # module StepMqtt
