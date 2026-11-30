# Stub for the Hass module: records what the apps publish. Tests of apps include it instead of the real module.
# The steps are the real ones from `step_hass.jl`, running on stand-ins for the client functions.
module Hass

import ..StepBase, ..StepConversion, ..StepTolerance, ..StepRegex, ..StepBuffer

const SENSORS = Dict{String,Any}()
const ATTRIBUTES = Dict{String,Any}()
# Entities that do not exist in the stub Home Assistant.
const MISSING_ENTITIES = Set{String}()

client() = nothing
entity_exists(::Any, id) = !(id in MISSING_ENTITIES)
state(::Any, id) = haskey(SENSORS, id) ? (; state = string(SENSORS[id])) : nothing

function set_state(::Any, id, value; attributes = Dict{String,Any}())
    SENSORS[id] = value
    ATTRIBUTES[id] = attributes
    return nothing
end

include(joinpath(@__DIR__, "..", "base", "integrations", "hass", "step_hass.jl"))

end # module Hass
