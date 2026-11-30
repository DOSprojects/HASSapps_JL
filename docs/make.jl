# =============================================================================
# IMPORTS
# =============================================================================

using Documenter, MaterialDocs, DocumenterCodeBlocks
using Markdown
include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core

# =============================================================================
# BUILD MODES AND REPO
# =============================================================================

const INCLUDE_PRIVATE = true  # document names with a leading underscore
const SCAN_TODOS = true       # scan sources for `# TODO` comments and build the TODO page
const PUBLISH = "publish" in ARGS  # publish: "source" links point to `DOCS_REPOSITORY`, output in `docs/build_site`; else local file links in `docs/build_local`
const BUILD_DIR = PUBLISH ? "build_site" : "build_local"
const DOCS_REPOSITORY = Documenter.Remotes.GitHub("DOSprojects", "HASSapps_JL")

# Remote whose file links are `file:///` URLs of the checkout, for browsing the built docs offline.
struct LocalRemote <: Documenter.Remotes.Remote
    root::String
end
Documenter.Remotes.repourl(remote::LocalRemote) = "file:///" * rstrip(replace(remote.root, '\\' => '/'), '/')
function Documenter.Remotes.fileurl(remote::LocalRemote, ref, filename, linerange)
    url = "$(Documenter.Remotes.repourl(remote))/$(lstrip(filename, '/'))"
    linerange === nothing && return url
    return "$(url)#L$(first(linerange))-L$(last(linerange))"
end
Documenter.Remotes.issueurl(remote::LocalRemote, issuenumber) = Documenter.Remotes.repourl(remote)

const SOURCE_REMOTE = PUBLISH ? DOCS_REPOSITORY : LocalRemote(abspath(joinpath(@__DIR__, "..")))

# =============================================================================
# CONSTANTS AND CONFIGURATION
# =============================================================================

# Modules and integrations are loaded into Main like the bootstrap does, because they refer to `HA_Core` there.
# Paths are relative to `base/`.
include(joinpath(@__DIR__, "..", "base", "modules", "sun", "sun.jl"))
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_base.jl"))
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_conversion.jl"))
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_tolerance.jl"))
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_regex.jl"))
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_buffer.jl"))
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_stat.jl"))
include(joinpath(@__DIR__, "..", "base", "integrations", "hass", "hass.jl"))
include(joinpath(@__DIR__, "..", "base", "integrations", "hass_sim", "hass_sim.jl"))
include(joinpath(@__DIR__, "..", "base", "integrations", "http_listen", "http_listen.jl"))
include(joinpath(@__DIR__, "..", "base", "integrations", "http_call", "http_call.jl"))
include(joinpath(@__DIR__, "..", "base", "integrations", "modbus", "modbus.jl"))
# The device integration is loaded only because an app needs it; it has no API pages.
include(joinpath(@__DIR__, "..", "base", "integrations", "device", "device.jl"))
include(joinpath(@__DIR__, "..", "project", "modules", "energy", "solar.jl"))
include(joinpath(@__DIR__, "..", "project", "modules", "energy", "energy.jl"))
include(joinpath(@__DIR__, "..", "project", "modules", "almanak", "almanak.jl"))
# Apps define their types in `Main`; they are documented through `app_modules`, not `api_modules`.
for (root, _, files) in walkdir(joinpath(@__DIR__, "..", "project", "apps")), file in sort(files)
    endswith(file, ".jl") && include(joinpath(root, file))
end

const api_modules = [
    HA_Core,
    HA_Core.TimeUtil,
    HA_Core.BackoffUtil,
    Main.Hass,
    Main.Hass.StepHass,
    Main.HassSim,
    Main.HttpListen,
    Main.HttpCall,
    Main.HttpCall.StepHttpCall,
    Main.Modbus,
    Main.Modbus.StepModbus,
    Main.Sun,
    Main.StepBase,
    Main.StepConversion,
    Main.StepTolerance,
    Main.StepRegex,
    Main.StepBuffer,
    Main.StepStat,
    Main.Solar,
    Main.Energy,
    Main.Almanak,
]
const app_modules = [Main]

# =============================================================================
# HELPER FUNCTIONS AND UTILITIES
# =============================================================================

"""
Append the entries of every documented `Dict` constant to its docstring, because `@autodocs` shows only the docstring.
"""
function document_constant_values!(modules)
    for mod in modules
        meta = Base.Docs.meta(mod)
        for (binding, multidoc) in collect(meta)
            binding isa Base.Docs.Binding && binding.mod === mod || continue
            isdefined(mod, binding.var) && isconst(mod, binding.var) || continue
            value = getfield(mod, binding.var)
            value isa AbstractDict || continue
            docstr = get(multidoc.docs, Union{}, nothing)
            docstr === nothing && continue
            entries = sort!(["$(repr(k)) => $(repr(v))" for (k, v) in value])
            text = string(join(docstr.text), "\n\nValue:\n\n```julia\n", join(entries, "\n"), "\n```")
            multidoc.docs[Union{}] = Base.Docs.DocStr(Core.svec(text), nothing, docstr.data)
        end
    end
end
document_constant_values!(api_modules)

"""
Call signature with the parameter names of a function definition, such as `localtime_iso(app::AbstractApp)`, or `nothing`.
Documenter shows only the argument types (`Tuple{AbstractApp}`).
"""
function function_signature(code)
    try
        expr = Meta.parse(code)
        expr isa Expr && expr.head in (:function, :(=)) || return nothing
        head = expr.args[1]
        # Drop `where` clauses and return types; the call itself carries the names.
        while head isa Expr && head.head in (:where, :(::))
            head = head.args[1]
        end
        head isa Expr && head.head == :call || return nothing
        return replace(string(head), r"#= [^=]*=# " => "")
    catch
        return nothing
    end
end

"""
Kind of a definition, from its source text: `struct`, `abstract type`, `dict`, `const`, `macro`, `module` or `function`.
"""
function definition_kind(code)
    startswith(code, r"(mutable\s+)?struct\b") && return "struct"
    startswith(code, r"abstract\s+type\b") && return "abstract type"
    startswith(code, r"primitive\s+type\b") && return "type"
    startswith(code, r"macro\b") && return "macro"
    startswith(code, r"module\b") && return "module"
    startswith(code, r"const\b") && return occursin(r"\A[^\n=]*=\s*(Dict|Base\.Dict|Dict\{)", code) ? "dict" : "const"
    return "function"
end

"""
Lines `(first, last)` of the definition after the docstring that starts at `from`, found by parsing the docstring and the
expression after it. Falls back to `(from, fallback)` when the code cannot be parsed.
"""
function definition_range(lines, from, fallback)
    text = join(lines[from:end], "\n")
    try
        expr, pos = Meta.parse(text, 1; raise = false)
        # A docstring directly above its definition parses as one `@doc` expression; one separated by a blank line parses as two.
        expr isa AbstractString && ((_, pos) = Meta.parse(text, pos; raise = false))
        last_line = from + count('\n', rstrip(text[1:prevind(text, pos)]))
        startswith(text, "\"") || return from, last_line
        doc_end = startswith(text, "\"\"\"") ? last(findnext("\"\"\"", text, 4)) : last(findnext(r"(?<!\\)\"", text, 2))
        return from + count('\n', text[1:doc_end]) + 1, last_line
    catch
        return from, fallback
    end
end

"""
Write `build/source/<rel>.html`: the whole source file with Julia syntax colors on a black background.
The range of the clicked docstring is marked and scrolled into view from the URL (`#L23-L30`).
"""
function write_source_page(build_dir, rel, lines)
    escape_html(s) = replace(s, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;")
    out = joinpath(build_dir, "source", rel * ".html")
    mkpath(dirname(out))
    numbers = join(("<a id=\"L$n\" href=\"#L$n\">$n</a>" for n in eachindex(lines)), "\n")
    code = escape_html(join(lines, "\n"))
    open(out, "w") do io
        print(io, """
<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>$rel</title>
<link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/styles/github-dark.min.css">
<style>
body { margin: 0; background: #000; color: #e6edf3; font: 13px/20px Consolas, "Courier New", monospace; }
h1 { margin: 0; padding: 8px 16px; font: 14px/20px Consolas, monospace; background: #161b22; position: sticky; top: 0; z-index: 2; }
.wrap { position: relative; display: flex; padding: 8px 0; }
.gutter { padding: 0 12px; text-align: right; color: #6e7681; user-select: none; }
.gutter a { display: block; color: inherit; text-decoration: none; }
pre { margin: 0; flex: 1; overflow-x: auto; }
pre code.hljs { padding: 0; background: transparent; font: inherit; line-height: 20px; }
#mark { position: absolute; left: 0; right: 0; background: rgba(88, 166, 255, 0.18); pointer-events: none; display: none; }
</style></head><body>
<h1>$rel</h1>
<div class="wrap"><div id="mark"></div>
<div class="gutter">$numbers</div>
<pre><code class="language-julia">$code</code></pre></div>
<script src="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/highlight.min.js"></script>
<script src="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/languages/julia.min.js"></script>
<script>
hljs.highlightAll();
const m = location.hash.match(/^#L(\\d+)(?:-L(\\d+))?\$/);
if (m) {
  const from = +m[1], to = +(m[2] || m[1]), mark = document.getElementById("mark");
  mark.style.top = (8 + (from - 1) * 20) + "px";
  mark.style.height = ((to - from + 1) * 20) + "px";
  mark.style.display = "block";
  window.scrollTo(0, Math.max(0, 8 + (from - 1) * 20 - 120));
}
</script></body></html>
""")
    end
end

"""
Move the "source" link of every docstring in the built HTML to a collapsible block at the bottom of the docstring frame.
The block shows that part of the code; its title links to a colored page with the whole file (in a new tab).
"""
function embed_source_blocks(build_dir)
    root = joinpath(@__DIR__, "..")
    link = r"<a class=\"md-docstring-source\" href=\"[^\"]*?((?:base|project)/[^\"#]+\.jl)#L(\d+)(?:-L(\d+))?\"[^>]*>source</a>\s*"
    escape_html(s) = replace(s, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;")
    source_files = Dict{String,Vector{String}}()
    for (dir, _, files) in walkdir(build_dir), file in files
        endswith(file, ".html") || continue
        startswith(relpath(dir, build_dir), "source") && continue
        path = joinpath(dir, file)
        html = read(path, String)
        occursin("md-docstring-source", html) || continue
        out = IOBuffer()
        pos = 1
        opening = "<div class=\"md-docstring\" id="
        while (start = findnext(opening, html, pos)) !== nothing
            # Find the closing tag of this docstring frame by counting nested divs.
            depth, stop = 0, nothing
            for m in eachmatch(r"<div\b|</div>", html[first(start):end])
                depth += m.match == "</div>" ? -1 : 1
                if depth == 0
                    stop = first(start) + m.offset + length("</div>") - 2
                    break
                end
            end
            stop === nothing && break
            frame = html[first(start):stop]
            m = match(link, frame)
            if m !== nothing
                rel, first_line, last_line = m.captures
                lines = get!(() -> readlines(joinpath(root, rel)), source_files, rel)
                from, to = definition_range(lines, parse(Int, first_line), last_line === nothing ? parse(Int, first_line) : parse(Int, last_line))
                page = replace(relpath(joinpath(build_dir, "source", rel * ".html"), dir), '\\' => '/')
                toggle = "<a class=\"md-docstring-source\" href=\"#\" title=\"Show source\" " *
                         "onclick=\"var b=this.closest('.md-docstring').querySelector('.md-source');b.hidden=!b.hidden;return false\">source</a>\n"
                block = "<div class=\"md-source\" hidden>" *
                        "<a class=\"md-source-file\" href=\"$page#L$from-L$to\" target=\"_blank\" rel=\"noopener\">$rel, lines $from-$to</a>" *
                        "<pre><code class=\"language-julia\">$(escape_html(join(lines[from:to], "\n")))</code></pre></div>\n"
                frame = replace(frame, link => toggle)
                code = join(lines[from:to], "\n")
                kind = definition_kind(code)
                signature = kind == "function" ? function_signature(code) : nothing
                signature === nothing || (frame = replace(frame, r"(<span class=\"md-docstring-sig\">).*?(</span>)"s => SubstitutionString("\\1$(escape_html(signature))\\2"); count = 1))
                frame = replace(frame, "<h4 class=\"md-docstring-binding\">" => "<h4 class=\"md-docstring-binding md-kind-$(replace(kind, ' ' => '-'))\">"; count = 1)
                # Order in the header: name, kind label, then the signature on its own line.
                frame = replace(frame, "</code>" => "</code><span class=\"md-kind\">$kind</span>"; count = 1)
                frame = replace(frame, " \u2014 <span class=\"md-docstring-sig\">" => "<span class=\"md-docstring-sig\">")
                frame = frame[1:end-length("</div>")] * block * "</div>"
            end
            print(out, html[pos:first(start)-1], frame)
            pos = stop + 1
        end
        print(out, html[pos:end])
        write(path, take!(out))
    end
    for (rel, lines) in source_files
        write_source_page(build_dir, rel, lines)
    end
end

"""
Return the module docstring at the top of `path` as Markdown text, or `nothing`.
"""
function file_header(path)
    m = match(r"\A(?:\s*(?:using|import)[^\n]*\n)*\s*\"\"\"[ \t]*\r?\n?(.*?)\r?\n\"\"\""s, read(path, String))
    m === nothing && return nothing
    # `@ref` links in headers cannot resolve outside the module, so they are written as plain code.
    return replace(String(m.captures[1]), r"\[(`[^`]+`)\]\(@ref\)" => s"\1")
end

"""
Names of source files that another file under `base/` includes (their modules are nested).
"""
function included_file_names()
    names = Set{String}()
    for top in ("base", "project"), (root, _, files) in walkdir(joinpath(@__DIR__, "..", top))
        for file in files
            endswith(file, ".jl") || continue
            for m in eachmatch(r"include\(\"([^\"]+\.jl)\"\)", read(joinpath(root, file), String))
                push!(names, basename(m.captures[1]))
            end
        end
    end
    return names
end

"""
Write one generated `@autodocs` page per loaded source file under `base/modules`, `base/integrations`
and `base/core`.
"""
function generate_api_pages()
    nested_files = included_file_names()
    api_files_dir = joinpath(@__DIR__, "src_generated", "api_files")
    rm(api_files_dir; recursive = true, force = true)
    generated_pages = Set{String}()
    for (top, folder) in (("base", "modules"), ("base", "integrations"), ("base", "core"), ("project", "modules"), ("project", "apps"))
        for (root, _, files) in walkdir(joinpath(@__DIR__, "..", top, folder))
            for file in sort(files)
                endswith(file, ".jl") || continue
                rel = replace(relpath(joinpath(root, file), joinpath(@__DIR__, "..", top)), '\\' => '/')
                # device and mqtt are not loaded by this docs build, so their modules are not in `api_modules`.
                any(startswith(rel, p) for p in ("integrations/device/", "integrations/mqtt/")) && continue
                # Project pages live under `project/`; base pages keep their short paths.
                page_rel = (top == "project" ? "project/" : "") * splitext(rel)[1] * ".md"
                md_path = joinpath(api_files_dir, page_rel)
                push!(generated_pages, "api_files/$page_rel")
                mkpath(dirname(md_path))
                # Forward slashes keep the generated `@autodocs` block valid Julia on Windows.
                open(md_path, "w") do io
                    println(io, "# `$top/$rel`\n")
                    header = file_header(joinpath(root, file))
                    # Docstrings of top-level modules are not registered by Julia; nested modules are shown by `@autodocs`.
                    # Files without their own module (such as `logging.jl`) always need their header written here.
                    has_module = occursin(r"^module "m, read(joinpath(root, file), String))
                    if header !== nothing && !(has_module && file in nested_files)
                        println(io, header, "\n")
                    end
                    println(io, "```@autodocs")
                    println(io, "Modules = [$(join(string.(folder == "apps" ? app_modules : api_modules), ", "))]")
                    println(io, "Pages = [\"$top/$rel\"]")
                    println(io, "Private = $INCLUDE_PRIVATE")
                    println(io, "Order = [:module, :constant, :type, :function, :macro]")
                    println(io, "```")
                end
            end
        end
    end
    return generated_pages
end

"""
Scan `base/` and `project/` for `# TODO` comments, warn about each one, and write them to `src_generated/todos.md`.
"""
function generate_todo_page()
    todos = String[]
    if !SCAN_TODOS
        mkpath(joinpath(@__DIR__, "src_generated"))
        open(joinpath(@__DIR__, "src_generated", "todos.md"), "w") do io
            println(io, "# Pending TODOs\n")
            println(io, "TODO scan disabled (`SCAN_TODOS = false`).")
        end
        return
    end
    for folder in ("base", "project")
        for (root, _, files) in walkdir(joinpath(@__DIR__, "..", folder))
            for file in sort(files)
                endswith(file, ".jl") || continue
                full_path = joinpath(root, file)
                rel = relpath(full_path, joinpath(@__DIR__, ".."))
                for (line_num, line) in enumerate(eachline(full_path))
                    m = match(r"#\s*TODO:?\s*(.*)", line)
                    m === nothing && continue
                    msg = strip(m.captures[1])
                    @warn "TODO found in $rel:$line_num -> $msg"
                    push!(todos, "- **`$rel` (line $line_num):** $msg")
                end
            end
        end
    end
    mkpath(joinpath(@__DIR__, "src_generated"))
    open(joinpath(@__DIR__, "src_generated", "todos.md"), "w") do io
        println(io, "# Pending TODOs\n")
        if isempty(todos)
            println(io, "No pending `# TODO` items found in `base/` or `project/`.")
        else
            println(io, "!!! warning \"Unresolved Code & Documentation TODOs\"")
            println(io, "    The following `# TODO` comments were detected during the build:\n")
            for item in todos
                println(io, "    ", item)
            end
        end
    end
end

"""
Merge the hand-written `src` and the generated `src_generated` pages into `src_final`, the source Documenter builds from. Recreated on every run.
"""
function prepare_source_dir()
    src_final = joinpath(@__DIR__, "src_final")
    rm(src_final; recursive = true, force = true)
    cp(joinpath(@__DIR__, "src"), src_final)
    for entry in readdir(joinpath(@__DIR__, "src_generated"))
        cp(joinpath(@__DIR__, "src_generated", entry), joinpath(src_final, entry); force = true)
    end
    return src_final
end

function collect_page_paths(pages)
    paths = Set{String}()
    for page in pages
        value = page.second
        if value isa AbstractString
            push!(paths, value)
        else
            union!(paths, collect_page_paths(value))
        end
    end
    return paths
end

function validate_api_pages(generated_pages, pages, source_dir)
    navigation_pages = collect_page_paths(pages)
    missing_navigation = setdiff(generated_pages, navigation_pages)
    missing_files = Set(
        page for page in navigation_pages if startswith(page, "api_files/") &&
        !isfile(joinpath(source_dir, page))
    )
    isempty(missing_navigation) || error(
        "API navigation misses generated pages:\n" *
        join(sort(collect(missing_navigation)), "\n")
    )
    isempty(missing_files) || error(
        "API navigation references missing pages:\n" *
        join(sort(collect(missing_files)), "\n")
    )
end

# =============================================================================
# FUNCTION FOR GENERATING DOCUMENTATION
# =============================================================================

"""
Navigation entries for the generated project pages: the modules and the apps grouped by their app folder.
"""
function project_navigation(generated_pages)
    title(page) = replace(titlecase(replace(splitext(basename(page))[1], "_" => " ")), "Hass" => "Hass")
    modules = sort([p for p in generated_pages if startswith(p, "api_files/project/modules/")])
    apps = sort([p for p in generated_pages if startswith(p, "api_files/project/apps/")])
    groups = Pair{String,Any}[]
    for folder in unique(basename(dirname(p)) for p in apps)
        push!(groups, folder => [title(p) => p for p in apps if basename(dirname(p)) == folder])
    end
    return [
        "Overview" => "7_project/overview.md",
        "Modules" => [title(p) => p for p in modules],
        "Apps" => groups,
    ]
end

function build_docs()
    generated_pages = generate_api_pages()
    generate_todo_page()
    src_final = prepare_source_dir()

    makedocs(
        sitename = "HASSapps_JL",
        source = src_final,
        build = BUILD_DIR,
        modules = api_modules,
        clean = true,
        plugins = [
            CodeBlocks(;
                languages = ["julia"],
                reference_links = true,
                popups = true,
                line_numbers = true,
                repl_line_numbers = true,
                min_lines = 4,
                line_counter = :named,
            ),
        ],
        format = Material3(
            theme = :ocean_depth,
            dark_mode = :toggle,
            prettyurls = PUBLISH || get(ENV, "CI", nothing) == "true",
            ansicolor = true,
            collapselevel = 1,
            edit_link = :commit,
            assets = ["assets/custom.css"],
        ),
        pages = (pages = [
            "Home" => "index.md",
            "Functional Description" => [
                "System overview" => "1_functional_description/system-overview.md",
                "App lifecycle" => "1_functional_description/app-lifecycle.md",
                "Triggers and events" => "1_functional_description/triggers-and-events.md",
                "Steps" => "1_functional_description/steps.md",
            ],
            "Development" => [
                "Development setup" => "2_development/dev_setup.md",
                "Repository structure" => "2_development/repository-structure.md",
                "Local run" => "2_development/local-run.md",
                "Remote deployment" => "2_development/remote-deployment.md",
            ],
            "Configuration" => [
                "Docker installation" => "3_install_config/docker-installation.md",
                "Project configuration" => "3_install_config/project-configuration.md",
                "Secrets" => "3_install_config/secrets.md",
            ],
            "Use" => ["Examples" => "4_use/examples.md"],
            "API Reference" => [
                "Overview" => "5_api_reference/index.md",
                "HA_Core" => [
                    "Module" => "api_files/core/_core.md",
                    "Apps" => "api_files/core/app_base.md",
                    "Engine" => "api_files/core/engine.md",
                    "Triggers" => "api_files/core/triggers.md",
                    "Handle registry" => "api_files/core/handle_registry.md",
                    "Lifecycle" => "api_files/core/lifecycle.md",
                    "App reload" => "api_files/core/app_reload.md",
                    "App stats" => "api_files/core/app_stats.md",
                    "App health" => "api_files/core/app_health.md",
                    "Link status" => "api_files/core/link_status.md",
                    "Callback watch" => "api_files/core/callback_watch.md",
                    "Logging" => "api_files/core/logging.md",
                    "Project store" => "api_files/core/project_store.md",
                    "Integration registry" => "api_files/core/integration_registry.md",
                    "Backoff" => "api_files/core/backoff_util.md",
                    "Time utilities" => "api_files/core/time_util.md",
                ],
                "Sun" => [
                    "Module" => "api_files/modules/sun/sun.md",
                ],
                "Steps" => [
                    "Base" => "api_files/modules/steps/step_base.md",
                    "Buffer" => "api_files/modules/steps/step_buffer.md",
                    "Conversion" => "api_files/modules/steps/step_conversion.md",
                    "Regex" => "api_files/modules/steps/step_regex.md",
                    "Stat" => "api_files/modules/steps/step_stat.md",
                    "Tolerance" => "api_files/modules/steps/step_tolerance.md",
                ],
                "Hass" => [
                    "Module" => "api_files/integrations/hass/hass.md",
                    "Types" => "api_files/integrations/hass/types.md",
                    "Connection" => "api_files/integrations/hass/connection.md",
                    "StepHass" => "api_files/integrations/hass/step_hass.md",
                ],
                "HassSim" => [
                    "Module" => "api_files/integrations/hass_sim/hass_sim.md"
                ],
                "HttpListen" => [
                    "Module" => "api_files/integrations/http_listen/http_listen.md"
                ],
                "HttpCall" => [
                    "Module" => "api_files/integrations/http_call/http_call.md",
                    "StepHttpCall" => "api_files/integrations/http_call/step_http_call.md",
                ],
                "OAuth" => [
                    "Module" => "api_files/integrations/oauth2/oauth2.md",
                ],
                "Modbus" => [
                    "Module" => "api_files/integrations/modbus/modbus.md",
                    "StepModbus" => "api_files/integrations/modbus/step_modbus.md",
                ],
            ],
            "Home Assistant Packages" => ["Packages" => "6_hass_packages/hass-packages.md"],
            "Project" => project_navigation(generated_pages),
            "TODOs" => "todos.md",
        ]; validate_api_pages(generated_pages, pages, src_final); pages),
        warnonly = [:missing_docs, :cross_references],
        remotes = Dict(
            joinpath(@__DIR__, "..") => (
                SOURCE_REMOTE,
                "0000000000000000000000000000000000000000",
            ),
        ),
    )
    embed_source_blocks(joinpath(@__DIR__, BUILD_DIR))
    if PUBLISH
        deploydocs(
            repo = "github.com/DOSprojects/HASSapps_JL.git",
            devbranch = "main",
            target = BUILD_DIR,
        )
    end
end

# =============================================================================
# MAIN
# =============================================================================

build_docs()
