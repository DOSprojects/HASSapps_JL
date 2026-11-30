# HASSapps_JL Coding Instructions

Julia 1.13 project. Rules for specific paths live in `.github/instructions/`:

- `steps.instructions.md`: `base/modules/steps/**`
- `apps.instructions.md`: `project/apps/**`
- `integrations.instructions.md`: `base/integrations/**`, `base/core/**`
- `tests.instructions.md`: `test/**`

Read the matching file before editing those paths.

## Project shape

- This is a Julia 1.13 project (`Project.toml` and the Docker image `julia:1.13.3-trixie`).
- Runtime bootstrap: `base/HASSapp.jl`.
- Core framework: `base/core/_core.jl` and files under `base/core/`.
- Modules (shared code, one Julia module each, no engine and no startup): `base/modules/<name>/<name>.jl` and `project/modules/<name>/<name>.jl`.
- Integrations (connect to a system, start with the engine): `base/integrations/<name>/<name>.jl` and `project/integrations/<name>/<name>.jl`.
- Applications: `project/apps/`.
- Runtime configuration: `project/_config/project.toml` and `project/_config/secrets.toml`; both are uploaded to the NUC.
- Deployment settings (`nuc_user`, `nuc_host`, `nuc_root`, ...) live in `secrets.toml` in the repository root, never in `project/`.
- Docker files are in `_docker/`; `Project.toml` and `Manifest.toml` stay in the root. The image is built on the NUC, not in the Portainer Web editor.
- Tests: `test/`.

## Hard rules

- NEVER print, log, or commit secrets or access tokens.
- NEVER edit `Manifest.toml` by hand. NEVER commit or create branches unless asked.
- `project/_config/project.toml` is the authoritative runtime configuration. Load only what it lists: `[modules]` and `[integrations]`. The apps are listed as `apps = [...]` in `project/_config/apps.toml`.
- NEVER reintroduce recursive module, integration or app auto-discovery.
- Missing required configuration, module, integration or app files MUST fail with a clear error.
- Prefer explicit errors over silent fallback. Preserve public APIs unless the task requires a breaking change.
- Keep bootstrap code generic. Integration-specific configuration and startup belong in the integration.

## Style (all Julia)

- `.JuliaFormatter.toml` is the formatting authority (`margin = 180`). Format a changed file with the Julia VS Code extension (`julialang.language-julia`).
- Keep signatures on one line when practical. Preserve type annotations and the formatting of untouched code.
- Section banners (follow `astro_almanak`): `# ====` only for major top-level divisions; `# ----` only for a subsection inside one. No banner above each function.
- Every file has a header docstring. Module docstrings explain the purpose, how the parts work together, and list the main types, functions and helpers.
- Public types and functions have docstrings. Do not repeat the signature. Escape a literal `$` as `\$`, because docstrings interpolate at module load.
- Every struct has a docstring above it with a `# Fields` section: ``- `name::Type`: purpose``. No inline `#` comments for fields.
- Docstring lists: one item per line, up to 210 characters. Split longer items into sentences.
- Add comments only for non-obvious control flow or lifecycle behaviour.
- `_` prefix for internal, non-exported names. Public cross-module APIs have no underscore and are exported when used unqualified.
- No one-line wrapper that only forwards a call, unless it marks a public or lifecycle boundary.

## Validation

- Run project tests after code changes: `julia --pkgimages=no --project=. test\runtests.jl`. Run focused tests for the touched module when possible.
- Validate changed Julia files for errors before finishing. Do not claim tests pass when a command failed; report unrelated existing failures separately.
- Add or update packages on Windows with `JULIA_PKG_PRECOMPILE_AUTO=0`.

## Lifecycle and app rules

Detailed rules are in the scoped instruction files listed at the top of this file.

