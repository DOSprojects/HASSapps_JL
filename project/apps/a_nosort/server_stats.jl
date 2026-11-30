"""Docker and host statistics app.

Reads host memory, uptime, load, and selected physical disks, then queries the Docker Engine API for container status,
health, restart count, CPU, memory, network, and block-I/O metrics. Timer callbacks publish summary sensors and periodic
structured log records. Docker socket access must be provided by the container runtime.

# Main helpers
- `_host_metrics`: collect `/proc` memory, load, uptime, and configured physical disks.
- `_container_rows`: query Docker Engine and calculate per-container deltas.
- `_publish`: publish running count and flattened host/container attributes.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Docker container and host statistics app.
using Dates
using JSON3
using Sockets
using HTTP
using .HA_Core
import .HA_Core: app_config, initialize!

"""
App that publishes Docker and host statistics.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppServerStats <: AbstractApp
    ctx::AppContext
end

"Icon per Docker container status, shown in the `containers_rows` attribute."
const STATUS_ICONS = Dict("running" => "▶", "created" => "○", "paused" => "⏸", "restarting" => "↻", "removing" => "🗑", "exited" => "■", "dead" => "✘")

"Icon per Docker container health, shown in the `containers_rows` attribute."
const HEALTH_ICONS = Dict("healthy" => "✔", "unhealthy" => "✘", "starting" => "…", "none" => "-")

"""
Static configuration of the app: log file and level and the settings: the Docker API URL (`docker_url`), the timers
(`interval_stats` and `interval_cpu_load` in seconds, `log_every` stats runs per log record), the sensors
(`hass_sensor_stats`, `hass_sensor_cpu_load`), the disks to report (`disk_fstypes`, `disk_device_prefixes`) and the
`/proc/meminfo` fields to report (`meminfo_fields`).
"""
app_config(::Type{AppServerStats}) = AppConfig(
    log_file = "/applog/docker.log",
    log_level = "INFO",
    settings = (; docker_url = "unix:///var/run/docker.sock", interval_stats = 900, log_every = 100,
        interval_cpu_load = 60, hass_sensor_stats = "sensor.server_stats", hass_sensor_cpu_load = "sensor.server_cpu_load",
        disk_fstypes = ("ext4",), disk_device_prefixes = ("/dev/sd",),
        meminfo_fields = (MemTotal = "total", MemAvailable = "available", MemFree = "free", SwapFree = "swap_free", SwapTotal = "swap_total")),
)

"Prepare the state for the CPU and I/O deltas and register the CPU load timer and the statistics timer."
function initialize!(app::AppServerStats)
    context(app).state[:cpu_prev] = Dict{String,Tuple{Int,Int}}()
    context(app).state[:io_prev] = Dict{String,NTuple{4,Int}}()
    context(app).state[:log_run] = 0
    add_handle!(app, "cpu_load", TrigEvery(7, context(app).config.settings.interval_cpu_load), on_cpu_load)
    add_handle!(app, "stats", TrigEvery(5, context(app).config.settings.interval_stats), on_stats)
end

"Return property or key `key` of a JSON value, or `default` when it has neither."
function _json_get(value, key, default = nothing)
    try
        return getproperty(value, Symbol(key))
    catch
        try
            return value[key]
        catch
            return default
        end
    end
end

"""
Get and decode a JSON answer from the Docker API, over the Unix socket for a `unix://` URL and over HTTP otherwise.

# Arguments
- `url::String`: Docker API URL.
- `path::String`: request path, e.g. `"/containers/json?all=1"`.
"""
function _docker_get(url::String, path::String)
    if startswith(url, "unix://")
        socket_path = url[8:end]
        socket = Sockets.connect(socket_path)
        try
            write(socket, "GET $path HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            flush(socket)
            response = read(socket, String)
            separator = findfirst("\r\n\r\n", response)
            separator === nothing && error("Docker API returned an invalid HTTP response")
            headers = lowercase(response[1:first(separator)-1])
            body = response[nextind(response, last(separator)):end]
            if occursin("transfer-encoding: chunked", headers)
                decoded = IOBuffer()
                position = firstindex(body)
                while position <= lastindex(body)
                    line_end = findnext("\r\n", body, position)
                    line_end === nothing && break
                    size = parse(Int, strip(body[position:first(line_end)-1]); base = 16)
                    size == 0 && break
                    data_start = nextind(body, last(line_end))
                    write(decoded, body[data_start:prevind(body, data_start + size)])
                    position = nextind(body, last(line_end) + size)
                    position = position <= lastindex(body) && body[position] == '\r' ? nextind(body, nextind(body, position)) : position
                end
                body = String(take!(decoded))
            end
            return JSON3.read(body)
        finally
            close(socket)
        end
    end
    response = HTTP.get(string(rstrip(url, '/'), path); request_timeout = 10)
    return JSON3.read(String(response.body))
end

"""
Read the host memory, uptime, load average and the configured disks from `/proc` and the file system.

# Arguments
- `app`: the app.

# Returns
A named tuple `(mem, uptime, cpu, disk)`.
"""
function _host_metrics(app)
    cfg = context(app).config.settings
    mem = Dict{String,Any}()
    for line in eachline("/proc/meminfo")
        parts = split(line, ':'; limit = 2)
        length(parts) == 2 || continue
        key, value = parts
        haskey(cfg.meminfo_fields, Symbol(key)) || continue
        mem["mem_$(cfg.meminfo_fields[Symbol(key)])"] = round(parse(Float64, split(strip(value))[1]) / 1024; digits = 1)
    end
    mem["mem_used"] = mem["mem_total"] - mem["mem_available"]
    uptime = round(parse(Float64, split(read("/proc/uptime", String))[1]) / 86400; digits = 1)
    loads = parse.(Float64, split(read("/proc/loadavg", String))[1:3])
    disk = Dict{String,Any}()
    for line in eachline("/proc/mounts")
        parts = split(line)
        length(parts) >= 3 || continue
        source, path, fstype = parts[1:3]
        any(prefix -> startswith(source, prefix), cfg.disk_device_prefixes) && fstype in cfg.disk_fstypes || continue
        try
            stat = statvfs(path)
            total = stat.blocks * stat.frsize
            free = stat.bavail * stat.frsize
            used = total - stat.bfree * stat.frsize
            disk[source] = Dict("name" => basename(source), "filesystem" => fstype, "total" => round(total / 1e9; digits = 2),
                "used" => round(used / 1e9; digits = 2), "free" => round(free / 1e9; digits = 2),
                "used_pct" => total == 0 ? 0.0 : round(used / (used + free) * 100; digits = 1))
        catch
        end
    end
    return (mem = mem, uptime = uptime, cpu = Dict("load1" => round(loads[1]; digits = 2), "load5" => round(loads[2]; digits = 2), "load15" => round(loads[3]; digits = 2)), disk = disk)
end

"""
Query the Docker API for every container: status, health, restarts, uptime, CPU, memory, and the network and block I/O rates
since the previous run. A container that fails is logged and skipped.

# Arguments
- `app`: the app; the previous CPU and I/O counters are kept in its state.

# Returns
One dictionary per container.
"""
function _container_rows(app)
    cfg = context(app).config.settings
    state = context(app).state
    rows = Dict{String,Any}[]
    containers = _docker_get(cfg.docker_url, "/containers/json?all=1")
    for container in containers
        id = String(_json_get(container, "Id", ""))
        try
            inspect = _docker_get(cfg.docker_url, "/containers/$id/json")
            status = String(_json_get(container, "State", "unknown"))
            health = _json_get(_json_get(inspect, "State", nothing), "Health", nothing)
            health_value = health === nothing ? "none" : String(_json_get(health, "Status", "none"))
            name = lstrip(String(first(_json_get(container, "Names", [id]))), '/')
            row = Dict{String,Any}("name" => name, "status" => status, "health" => health_value,
                "restarts" => Int(_json_get(inspect, "RestartCount", 0)), "uptime" => 0.0, "cpu" => 0.0,
                "mem" => 0.0, "mem_pct" => 0.0, "net_rx" => 0.0, "net_tx" => 0.0, "blk_r" => 0.0, "blk_w" => 0.0)
            if status == "running"
                started = String(_json_get(_json_get(inspect, "State", nothing), "StartedAt", ""))
                if length(started) >= 19
                    started_time = DateTime(started[1:19], dateformat"yyyy-mm-ddTHH:MM:SS")
                    row["uptime"] = round((datetime2unix(now(UTC)) - datetime2unix(started_time)) / 86400; digits = 1)
                end
                stats = _docker_get(cfg.docker_url, "/containers/$id/stats?stream=false&one-shot=true")
                cpu = _json_get(stats, "cpu_stats", nothing)
                previous = get(state[:cpu_prev], id, nothing)
                total = Int(_json_get(_json_get(cpu, "cpu_usage", nothing), "total_usage", 0))
                system = Int(_json_get(cpu, "system_cpu_usage", 0))
                if previous !== nothing && total > previous[1] && system > previous[2]
                    cpus = Int(_json_get(cpu, "online_cpus", 1))
                    row["cpu"] = round((total - previous[1]) / (system - previous[2]) * cpus * 100; digits = 2)
                end
                state[:cpu_prev][id] = (total, system)
                memory = _json_get(stats, "memory_stats", nothing)
                usage = Int(_json_get(memory, "usage", 0))
                row["mem"] = round(usage / 1048576; digits = 1)
                limit = Int(_json_get(memory, "limit", 0))
                limit > 0 && (row["mem_pct"] = round(usage / limit * 100; digits = 1))
                networks = _json_get(stats, "networks", Dict())
                net_rx = sum(Int(_json_get(network, "rx_bytes", 0)) for (_, network) in pairs(networks); init = 0)
                net_tx = sum(Int(_json_get(network, "tx_bytes", 0)) for (_, network) in pairs(networks); init = 0)
                blk_stats = _json_get(_json_get(stats, "blkio_stats", nothing), "io_service_bytes_recursive", nothing)
                blk_stats === nothing && (blk_stats = Any[])
                blk_r = sum(Int(_json_get(block, "value", 0)) for block in blk_stats if lowercase(String(_json_get(block, "op", ""))) == "read"; init = 0)
                blk_w = sum(Int(_json_get(block, "value", 0)) for block in blk_stats if lowercase(String(_json_get(block, "op", ""))) == "write"; init = 0)
                previous_io = get(state[:io_prev], id, (net_rx, net_tx, blk_r, blk_w))
                row["net_rx"] = round(max(net_rx - previous_io[1], 0) / cfg.interval_stats; digits = 1)
                row["net_tx"] = round(max(net_tx - previous_io[2], 0) / cfg.interval_stats; digits = 1)
                row["blk_r"] = round(max(blk_r - previous_io[3], 0) / cfg.interval_stats; digits = 1)
                row["blk_w"] = round(max(blk_w - previous_io[4], 0) / cfg.interval_stats; digits = 1)
                state[:io_prev][id] = (net_rx, net_tx, blk_r, blk_w)
            end
            push!(rows, row)
        catch error
            @warn("Docker container stats failed", container = id, reason = sprint(showerror, error))
        end
    end
    rows
end

"""
Publish the number of running containers with the host and container details as attributes, and the CPU load.

# Arguments
- `app`: the app.
- `host`: result of `_host_metrics`.
- `rows`: result of `_container_rows`.
"""
function _publish(app, host, rows)
    cfg = context(app).config.settings
    running = count(row -> row["status"] == "running", rows)
    display_rows = map(rows) do row
        display = copy(row)
        display["status"] = get(STATUS_ICONS, row["status"], "?")
        display["health"] = get(HEALTH_ICONS, row["health"], "?")
        display
    end
    attrs = Dict{String,Any}("containers_rows" => display_rows)
    for group_values in values(host)
        if group_values isa AbstractDict
            for (key, value) in pairs(group_values)
                attrs["host_$key"] = value
            end
        else
            attrs["host_uptime"] = group_values
        end
    end
    _publish_sensor(cfg.hass_sensor_stats, running, attrs, "stats")
    _publish_cpu_load(cfg, host)
end

"Write `value` and `attrs` to the Home Assistant sensor `id`; `trig` names the run in the log."
function _publish_sensor(id, value, attrs, trig)
    state = StepBase.PipelineState(Dict("state" => value, "attr" => attrs); trig)
    StepBase.section(state; log = true) do
        Hass.StepHass.set_sensor_attr(; id, state)
    end
end

"Publish the 15 minute load average with the 1 and 5 minute averages as attributes."
_publish_cpu_load(cfg, host) =
    _publish_sensor(cfg.hass_sensor_cpu_load, host.cpu["load15"], Dict("load1" => host.cpu["load1"], "load5" => host.cpu["load5"]), "cpu_load")

"""
Publish the 15 minute load average with the 1 and 5 minute averages as attributes.

# Arguments
- `app`: the app.
- `_`: unused timer payload.
"""
function on_cpu_load(app, _)
    host = _host_metrics(app)
    cfg = context(app).config.settings
    _publish_cpu_load(cfg, host)
end

"""
Collect and publish the host and container statistics, and log them every `settings.log_every` runs. The host metrics are
published alone when the Docker API is unavailable.

# Arguments
- `app`: the app.
- `_`: unused timer payload.
"""
function on_stats(app, _)
    host = _host_metrics(app)
    rows = try
        _container_rows(app)
    catch error
        @warn("Docker API unavailable; publishing host metrics only", reason = sprint(showerror, error))
        Dict{String,Any}[]
    end
    context(app).state[:log_run] += 1
    if context(app).state[:log_run] % context(app).config.settings.log_every == 1
        @info "Server stats" host = host containers = rows
    end
    _publish(app, host, rows)
end
