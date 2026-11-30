"""
Project store.

The single place where the project configuration comes together. It is built once by the bootstrap and passed to the engine, so apps, integrations and modules read paths, configuration and secrets from one object.

Contents:
- `ProjectStore`: project root, parsed configuration with secrets resolved, the secrets themselves, the app, integration, module and log folders as absolute paths, and the project time zone as a `LocalTime`.
- `resolve_secrets`: replaces every `{ secret = "name" }` entry in the configuration by the value from the secrets file. An unknown secret name is an error.
- `get_secret`: returns one secret by name for code that needs it directly. Never print, log or commit the result.
- `ProjectStore()`: a store with defaults (`apps`, `integrations`, `modules` and `log` folders, UTC), used by tests and tools without a project.

The configuration comes from `project/_config/project.toml` and the secrets from `project/_config/secrets.toml`. `[location]` with `latitude`, `longitude`, `elevation` and `time_zone` is required; a missing key is an error.
"""

# =============================================================================
# TYPES
# =============================================================================

"""
Project paths, parsed configuration, and secrets shared with apps.

# Fields
- `project_root::String`: Absolute project folder.
- `config::Dict{String,Any}`: Configuration with secrets resolved.
- `secrets::Dict{String,Any}`: Secret values by name.
- `app_dir::String`: Absolute app folder.
- `integration_dir::String`: Absolute project integration folder.
- `module_dir::String`: Absolute project module folder.
- `log_dir::String`: Absolute log folder.
- `local_time::LocalTime`: Time zone of the project.
"""
struct ProjectStore
    project_root::String
    config::Dict{String,Any}
    secrets::Dict{String,Any}
    app_dir::String
    integration_dir::String
    module_dir::String
    log_dir::String
    local_time::LocalTime
end

# =============================================================================
# CONSTRUCTION
# =============================================================================

"""
Replace nested `{ secret = \"name\" }` values with entries from `secrets`.

# Arguments
- `value`: configuration value or nested collection to resolve.
- `secrets::Dict{String,Any}`: configured secret values.
"""
function resolve_secrets(value, secrets::Dict{String,Any})
    if value isa AbstractDict
        if length(value) == 1 && haskey(value, "secret")
            name = String(value["secret"])
            haskey(secrets, name) || error("Secret '$name' is not configured")
            return secrets[name]
        end
        return Dict{String,Any}(
            String(key) => resolve_secrets(item, secrets) for (key, item) in value
        )
    elseif value isa AbstractVector
        return [resolve_secrets(item, secrets) for item in value]
    end
    return value
end

"""
Build the store from the parsed project configuration: resolve the secrets in the configuration and turn the configured
folders into absolute paths and the time zone into a `LocalTime`.

# Arguments
- `project_root::AbstractString`: root folder of the project.
- `config::Dict{String,Any}`: parsed `project.toml`.
- `secrets::Dict{String,Any}`: parsed `secrets.toml`.
"""
function ProjectStore(project_root::AbstractString, config::Dict{String,Any}, secrets::Dict{String,Any})
    root = abspath(String(project_root))
    resolved_config = resolve_secrets(config, secrets)
    engine_config = get(resolved_config, "engine", Dict{String,Any}())
    logs_config = get(resolved_config, "logs", Dict{String,Any}())
    location_config = get(resolved_config, "location", Dict{String,Any}())
    for key in ("latitude", "longitude", "elevation", "time_zone")
        haskey(location_config, key) || error("project.toml: [location].$key is required")
    end
    local_time = LocalTime(String(location_config["time_zone"]))
    ProjectStore(
        root,
        resolved_config,
        secrets,
        abspath(joinpath(root, String(engine_config["app_dir"]))),
        abspath(joinpath(root, String(engine_config["integration_dir"]))),
        abspath(joinpath(root, String(engine_config["module_dir"]))),
        abspath(joinpath(root, String(get(logs_config, "log_dir", "log")))),
        local_time,
    )
end

ProjectStore() = ProjectStore(
    pwd(),
    Dict{String,Any}(
        "engine" => Dict{String,Any}(
            "app_dir" => "apps",
            "integration_dir" => "integrations",
            "module_dir" => "modules",
            "log_dir" => "log",
        ),
        "location" => Dict{String,Any}("latitude" => 0.0, "longitude" => 0.0, "elevation" => 0.0, "time_zone" => "UTC"),
    ),
    Dict{String,Any}(),
)

"""
Return a named secret or throw when it is not configured.

# Arguments
- `store::ProjectStore`: project store holding the secrets.
- `name::AbstractString`: secret name.
"""
function get_secret(store::ProjectStore, name::AbstractString)
    haskey(store.secrets, name) || error("Secret '$name' is not configured")
    return store.secrets[name]
end
