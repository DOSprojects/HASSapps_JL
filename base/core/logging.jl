"""
App and engine logging.

Gives the engine a main log and every app its own log file. Both use rotating file loggers with a fixed one-line layout (`time level source: message`), so logs from different apps read the same.

Configuration:
- `[logs]` in the project config sets the directory, level, rotation size (`log_size`, for example `"1.2MB"`) and the number of old files kept (`log_generations`).
- `AppConfig` can override the file name, level and rotation limits per app.

Functions:
- `setup_main_log!`: send the engine log to the main log file; the console no longer shows it.
- `_app_logger`: build the file logger of one app.
- `_with_app_logger`: run a function with the logger of an app as the current logger; lifecycle and callbacks use it.
- `app_log`: log from an app at a chosen level.
- `_close_app_logger!`: close the file of an app when it stops.

Internals:
- `_FileLogger` writes and rotates one file, and `_rotate!` renames the old files.
- `_parse_level` and `_parse_size` read level names and sizes from the configuration.
"""

# =============================================================================
# CONSTANTS
# =============================================================================

"Level names accepted in the configuration, case-insensitive."
const _LOG_LEVELS = Dict(
    "DEBUG" => Logging.Debug,
    "INFO" => Logging.Info,
    "WARN" => Logging.Warn,
    "WARNING" => Logging.Warn,
    "ERROR" => Logging.Error,
)

"Level names as written in the log lines."
const _LEVEL_NAMES = Dict(
    Logging.Debug => "DEBUG",
    Logging.Info => "INFO",
    Logging.Warn => "WARN",
    Logging.Error => "ERROR",
)

# =============================================================================
# LOG FILES AND LEVELS
# =============================================================================

"""
Return the log file of an app: `config.log_file` under the project log directory, or `<name>.log` when unset.

# Arguments
- `store::ProjectStore`: project paths; `store.log_dir` is the log base.
- `config::AppConfig`: configuration for the app.
- `name::String`: registered app name.

# Returns
The app's log file path.
"""
function _app_log_path(store::ProjectStore, config::AppConfig, name::String)
    return _log_path(
        store,
        isempty(config.log_file) ? lowercase(name) * ".log" : config.log_file,
    )
end

# Leading separators are dropped so an absolute-looking name stays under the log base.
"""
Return the path of `filename` under the project log directory.
"""
_log_path(store::ProjectStore, filename::AbstractString) =
    joinpath(store.log_dir, lstrip(filename, ['/', '\\']))

"Convert a level name such as `\"WARNING\"` to a `LogLevel`."
_parse_level(level::LogLevel) = level
_parse_level(name::AbstractString) =
    get(() -> error("Unknown log level '$name'"), _LOG_LEVELS, uppercase(name))

"Convert a byte count or size such as `\"1.2MB\"` to bytes (1 MB = 1048576 bytes)."
function _parse_size(text)
    if text isa Integer
        text >= 0 || error("Invalid size $(repr(text)), expected a non-negative byte count")
        return Int(text)
    end
    m = text isa AbstractString ? match(r"^(\d+(?:\.\d+)?)MB$", text) : nothing
    m === nothing && error(
        "Invalid size $(repr(text)), expected a number followed by MB, for example \"1.2MB\"",
    )
    return round(Int, parse(Float64, m[1]) * 1_048_576)
end

# =============================================================================
# FILE LOGGER
# =============================================================================

"""
File logger with one line per message, for example `2026-10-31 17:02:14 INFO  HA_Core: Engine running`:
local time, level, source and message. Extra keyword values follow as `key=value` and an `exception` as its
message and stacktrace. The file is opened for every message and closed again, so a log that is edited, cut down or
removed while the app runs stays valid; a handle kept open would write at its old position and leave NUL bytes.

Rotation is by size, read from the file itself: when a message would take the file past `max_size` bytes, `path` becomes `path.1`,
older files shift up, and at most `generations` old files are kept. With `generations=0` the full file is
deleted instead of kept. `max_size=0` never rotates.

# Fields
- `path::String`: Current log file.
- `level::LogLevel`: Minimum level written.
- `source::String`: Name shown in each line; empty uses the module of the log call.
- `max_size::Int`: Rotation size in bytes; 0 = never rotate.
- `generations::Int`: Old files kept.
- `closed::Bool`: Set by `close`; messages logged afterwards are dropped.
- `lock::ReentrantLock`: Serializes writes and rotation.
"""
mutable struct _FileLogger <: AbstractLogger
    path::String
    level::LogLevel
    source::String
    max_size::Int
    generations::Int
    closed::Bool
    lock::ReentrantLock
end

"""
Create the logger of `path` and its file and folder. `source` names the app in each line; when empty the module
of the log call is used instead.

# Arguments
- `path::AbstractString`: log file; its folder is created.
- `level::LogLevel`: minimum level written.
- `source::AbstractString`: name shown in each line (keyword).
- `max_size::Integer`: rotation size in bytes, 0 = never rotate (keyword).
- `generations::Integer`: old files kept (keyword).
"""
function _FileLogger(path::AbstractString, level::LogLevel; source::AbstractString = "", max_size::Integer = 0, generations::Integer = 0)
    mkpath(dirname(path))
    close(open(path, "a"))
    return _FileLogger(
        String(path),
        level,
        String(source),
        max_size,
        generations,
        false,
        ReentrantLock(),
    )
end

Logging.min_enabled_level(l::_FileLogger) = l.level
# The minimum level is already enforced through `min_enabled_level`.
Logging.shouldlog(::_FileLogger, args...) = true

"Stop logging to the file; messages logged afterwards are dropped."
Base.close(l::_FileLogger) = lock(() -> l.closed = true, l.lock)

"Shift `path` to `path.1` and the older generations up, overwriting the oldest; the next message starts a new file."
function _rotate!(l::_FileLogger)
    if l.generations > 0
        for i = l.generations:-1:1
            src = i == 1 ? l.path : "$(l.path).$(i - 1)"
            isfile(src) && mv(src, "$(l.path).$i"; force = true)
        end
    else
        rm(l.path; force = true)
    end
    return nothing
end

"Write one log line: time, level, source, message, then the keyword values and an exception with its backtrace."
function Logging.handle_message(l::_FileLogger, level, message, _module, group, id, file, line; kwargs...)
    buf = IOBuffer()
    print(
        buf,
        Dates.format(now(), "yyyy-mm-dd HH:MM:SS"),
        " ",
        rpad(get(_LEVEL_NAMES, level, string(level)), 5),
        " ",
        isempty(l.source) ? nameof(_module) : l.source,
        ": ",
        message,
    )
    for (key, value) in kwargs
        key === :maxlog && continue
        if key === :exception
            print(buf, "\n")
            value isa Tuple ? showerror(buf, value[1], value[2]) : showerror(buf, value)
        else
            print(buf, " ", key, "=", repr(value))
        end
    end
    println(buf)
    bytes = take!(buf)
    lock(l.lock) do
        # A message from a task that outlived its app arrives after close and is dropped
        l.closed && return
        mkpath(dirname(l.path))
        size = isfile(l.path) ? filesize(l.path) : 0
        # An empty file takes even an oversized message instead of rotating again
        l.max_size > 0 && size > 0 && size + length(bytes) > l.max_size && _rotate!(l)
        open(io -> write(io, bytes), l.path, "a")
    end
    return nothing
end

# =============================================================================
# SETUP
# =============================================================================

"""
Rotation limits from `[logs]`: `log_size` in bytes, written as for example `"1.2MB"` (default `"1MB"`), and
`log_generations`, the number of old files kept (default 1).
"""
function _log_rotation(store::ProjectStore)
    logs = get(store.config, "logs", Dict{String,Any}())
    return _parse_size(get(logs, "log_size", "1MB")), get(logs, "log_generations", 1)
end

"File logger of an app, named `source` in its lines; `AppConfig` can override the `[logs]` rotation limits."
function _app_logger(store::ProjectStore, config::AppConfig, name::String)
    size, generations = _log_rotation(store)
    return _FileLogger(
        _app_log_path(store, config, name),
        config.log_level;
        source = name,
        max_size = something(config.log_size, size),
        generations = something(config.log_generations, generations),
    )
end

"""
Send engine messages to the main log file: `log_file` (default `main.log`) and `log_level` (default `INFO`)
under `[logs]`, rotated by `log_size` and `log_generations`. The console no longer shows them.
The log directory is created when it does not exist.
App callbacks log to their own app log file instead.

# Arguments
- `store::ProjectStore`: project paths and `[logs]` configuration.

# Returns
The new main logger.
"""
function setup_main_log!(store::ProjectStore)
    mkpath(store.log_dir)
    logs = get(store.config, "logs", Dict{String,Any}())
    size, generations = _log_rotation(store)
    logger = _FileLogger(
        _log_path(store, get(logs, "log_main", get(logs, "log_file", "main.log"))),
        _parse_level(get(logs, "log_level", "INFO"));
        max_size = size,
        generations = generations,
    )
    global_logger(logger)
    return logger
end

# =============================================================================
# APP LOGGING
# =============================================================================

"""
Run a function with the app logger active.

# Arguments
- `f::Function`: function to run.
- `ctx::AppContext`: app context containing the logger.
"""
function _with_app_logger(f::Function, ctx::AppContext)
    with_logger(f, ctx.logger)
end

"""
Log an app message through its configured file logger.

# Arguments
- `app::AbstractApp`: app that owns the logger.
- `level::LogLevel`: severity level of the message.
- `message`: message to log.
- `args`: optional logger arguments.
"""
function app_log(app::AbstractApp, level::LogLevel, message, args...)
    ctx = context(app)
    _with_app_logger(ctx) do
        @logmsg level message args...
    end
end

"""Close the app's log file; later messages from its tasks are dropped."""
function _close_app_logger!(ctx::AppContext)
    close(ctx.logger)
end
