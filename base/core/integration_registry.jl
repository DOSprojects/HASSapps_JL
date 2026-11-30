"""
Startup hooks for configured integrations.

Lets an integration start itself without the bootstrap knowing anything about it. This keeps `HASSapp.jl` generic: integration-specific configuration and startup belong in the integration.

How it works:
- An integration that needs startup calls `register_integration_startup!(name, startup)` while it loads, with a public `start_integration!(engine, config)` as `startup`.
- The bootstrap calls `start_integrations!` with the `[integrations]` tables of the project config and the configured integration names. Each hook gets the engine and its own configuration table.
- An integration without a hook is load-only and is skipped. An integration without a configuration table gets an empty one.
- Registering a second hook under the same name is an explicit error.
"""

# =============================================================================
# INTEGRATION STARTUP
# =============================================================================

"Startup hook per integration configuration name."
const _INTEGRATION_STARTUPS = Dict{String,Function}()

"""
Register `startup(engine, config)` for integration configuration name `name`.

# Arguments
- `name::AbstractString`: integration configuration name.
- `startup::Function`: startup hook accepting `(engine, config)`.

"""
function register_integration_startup!(name::AbstractString, startup::Function)
    key = String(name)
    haskey(_INTEGRATION_STARTUPS, key) && error("Integration startup already registered: $key")
    _INTEGRATION_STARTUPS[key] = startup
    return nothing
end

"""
Start registered integration hooks in `names`, passing each hook its engine and configuration table from `integrations`.
Integrations without a registered hook remain loaded but are not started.

# Arguments
- `engine`: application engine passed to each startup hook.
- `integrations::AbstractDict`: integration configuration tables by name.
- `names::AbstractVector`: configured integration names to start.

"""
function start_integrations!(engine, integrations::AbstractDict, names::AbstractVector)
    for name in String.(names)
        startup = get(_INTEGRATION_STARTUPS, name, nothing)
        startup === nothing && continue
        startup(engine, get(integrations, name, Dict{String,Any}()))
    end
    return nothing
end
