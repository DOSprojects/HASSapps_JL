"""
Main entry point for HASSapps_JL.

Starts the framework from the project configuration. Run it with `julia --project=. base/HASSapp.jl` (or include it in a REPL). It is deliberately generic: which modules and apps run is decided only by `project/_config/project.toml`.

Steps, in order:
- Include the core (`HA_Core`, with its nested `TimeUtil` module).
- Read `project/_config/project.toml` and `secrets.toml`, build the `ProjectStore` and the `Engine`. `[modules].core`, `[modules].project`, `[integrations].core` and `[integrations].project` are required, and `apps = [...]` in `apps.toml` is required; a missing key is an error.
- Include the modules listed in `[modules]` (built-in ones from `base/modules`, project ones from the project module folder) in the listed order. A module is shared code in one Julia module; it needs no engine and has no startup.
- Include only the integrations listed in `[integrations]` (built-in ones from `base/integrations`, project ones from the project integration folder) and start their registered hooks with `start_integrations!`. A listed module or integration that does not exist is an error, and so is a missing folder that has listed entries; an empty list needs no folder. There is no automatic discovery.
- Create the log directory, send the engine log to the main log file, and register and start the apps listed in `apps.toml` with `load_apps!`.
- Run the engine until Ctrl+C, then stop all apps.

Secrets are only read here to build the store; they are never printed or logged.
"""

# =============================================================================
# INCLUDES
# =============================================================================
using TOML
using Dates
using Revise
include(joinpath(@__DIR__, "core", "_core.jl"))
using .HA_Core

"Print a line on the console with the same time format as the log files."
console(message) = println(Dates.format(now(), "yyyy-mm-dd HH:MM:SS"), " ", message)

# =============================================================================
# FRAMEWORK PATHS, MODULES, APPS AND RUNTIME
# =============================================================================

# -----------------------------------------------------------------------------
# paths
# -----------------------------------------------------------------------------
"Root folder of the project."
const PROJECT_ROOT = normpath(joinpath(@__DIR__, ".."))

"Path of `project.toml`, the runtime configuration."
const CONFIG_PATH = joinpath(PROJECT_ROOT, "project", "_config", "project.toml")

"Path of `apps.toml`, the list of apps to run."
const APPS_CONFIG_PATH = joinpath(PROJECT_ROOT, "project", "_config", "apps.toml")

"Path of `secrets.toml`, the secrets of the project."
const SECRETS_PATH = joinpath(PROJECT_ROOT, "project", "_config", "secrets.toml")
# get configuration and secrets
config = TOML.parsefile(CONFIG_PATH)
apps_config = TOML.parsefile(APPS_CONFIG_PATH)
secrets = TOML.parsefile(SECRETS_PATH)

# -----------------------------------------------------------------------------
# create project store and engine instance
# -----------------------------------------------------------------------------
store = ProjectStore(PROJECT_ROOT, config, secrets)
engine = Engine(store)

# -----------------------------------------------------------------------------
# CONFIGURED MODULES
# -----------------------------------------------------------------------------
modules_config = get(store.config, "modules", Dict{String,Any}())
haskey(modules_config, "core") || error("Missing required configuration: [modules].core")
haskey(modules_config, "project") || error("Missing required configuration: [modules].project")
builtin_modules = modules_config["core"]
project_modules = modules_config["project"]

# -----------------------------------------------------------------------------
# CONFIGURED INTEGRATIONS
# -----------------------------------------------------------------------------
integrations_config = get(store.config, "integrations", Dict{String,Any}())
haskey(integrations_config, "core") || error("Missing required configuration: [integrations].core")
haskey(integrations_config, "project") || error("Missing required configuration: [integrations].project")
haskey(apps_config, "apps") && apps_config["apps"] isa AbstractVector || error("Missing required configuration: apps = [...] in $APPS_CONFIG_PATH")
builtin_integrations = integrations_config["core"]
project_integrations = integrations_config["project"]

# -----------------------------------------------------------------------------
# MODULE LOADING
# -----------------------------------------------------------------------------
# Load the configured modules, in the listed order, before the integrations and apps that refer to them.
for (directory, names) in (
    (joinpath(@__DIR__, "modules"), builtin_modules),
    (store.module_dir, project_modules),
)
    isempty(names) || isdir(directory) || error("Module directory does not exist: $directory")
    for name in String.(names)
        file = occursin('/', name) ? joinpath(directory, name * ".jl") : joinpath(directory, name, name * ".jl")
        isfile(file) || error("Configured module does not exist: $file")
        include(file)
    end
end

# -----------------------------------------------------------------------------
# INTEGRATION STARTUP
# -----------------------------------------------------------------------------
# Load explicitly selected built-in and project integrations, then start them.
for (directory, names) in (
    (joinpath(@__DIR__, "integrations"), builtin_integrations),
    (store.integration_dir, project_integrations),
)
    isempty(names) || isdir(directory) || error("Integration directory does not exist: $directory")
    for name in String.(names)
        file = joinpath(directory, name, name * ".jl")
        isfile(file) || error("Configured integration does not exist: $file")
        include(file)
    end
end
start_integrations!(engine, integrations_config, [builtin_integrations; project_integrations])

# -----------------------------------------------------------------------------
# CONFIGURED APPS
# -----------------------------------------------------------------------------
app_files = apps_config["apps"]

# -----------------------------------------------------------------------------
# APPLICATION STARTUP
# -----------------------------------------------------------------------------
# Engine messages go to the main log file.
setup_main_log!(store)
console("HASSapps_JL starting; log directory: $(store.log_dir)")
@info "Engine startup"
# Discover and start configured apps, then enter the event loop.
load_apps!(engine, store.app_dir; files = app_files)
console("HASSapps_JL running; press Ctrl+C to stop.")

# -----------------------------------------------------------------------------
# RUNTIME
# -----------------------------------------------------------------------------
# Enter the main event loop and handle runtime signals.
Base.exit_on_sigint(false)
try
    start_engine!(engine)
catch error
    error isa InterruptException || rethrow()
finally
    engine.running && stop_engine!(engine)
    console("HASSapps_JL stopped")
end
