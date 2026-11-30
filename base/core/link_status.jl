"""
Health of the links to other systems.

The integration counterpart of the app health: an integration (or an app that watches a system through Home Assistant) reports what happens on a link to a device, a broker or a service, and the supervisor adds one row per link to `health_snapshot`.

How it works:
- A link is known by its name, such as `"mqtt"`, `"modbus:192.168.0.198:8899"` or `"hass"`. The first report creates it; nothing is detected or guessed, so a link exists only when something reports it.
- `kind` tells what an exchange is: `:request` (one call and its answer), `:message` (a message in or out) or `:entity` (a status read from a Home Assistant entity). It is fixed by the first report.
- The state is one of `:idle` (no report yet), `:up`, `:down`, `:backoff` (the link is skipped until the next attempt), `:unavailable` (it cannot be judged, for example because Home Assistant is down) and `:stale`. `:stale` is computed: the link is `:up` but no exchange succeeded within `expect_every` seconds.
- Reporting never logs, because the integration or app already logs its own errors. The health loop writes every link to `health.log` with the app status.
- Links only report. There is nothing to restart; the integration retries on its own.

Main functions:
- `link_ok!`, `link_fail!`: count an exchange and set the state to `:up` or `:down`.
- `link_state!`: set the state without counting, with an optional error text.
- `link_reconnect!`: count a reconnect.
- `link_expect!`: set the largest age of `last_ok` before an `:up` link is `:stale`.
- `link_remove!`: forget a link that no longer exists.
- `link_snapshot`: one dictionary per link, sorted by name.
"""

# =============================================================================
# LINKS
# =============================================================================

"""
One link and its counters.

# Fields
- `name::String`: name of the link.
- `kind::Symbol`: what an exchange is, `:request`, `:message` or `:entity`.
- `state::Symbol`: last reported state.
- `since::Float64`: time of the last change of state.
- `last_ok::Float64`: time of the last successful exchange; `0` = never.
- `last_error::String`: text of the last error; empty = none.
- `n_ok::Int`: successful exchanges since the start.
- `n_fail::Int`: failed exchanges since the start.
- `n_reconnect::Int`: reconnects since the start.
- `expect_every::Float64`: seconds without a successful exchange before an `:up` link is `:stale`; `0` = never stale.
"""
mutable struct _Link
    name::String
    kind::Symbol
    state::Symbol
    since::Float64
    last_ok::Float64
    last_error::String
    n_ok::Int
    n_fail::Int
    n_reconnect::Int
    expect_every::Float64
end

"The links by name; every access holds `_LINK_LOCK`."
const _LINKS = Dict{String,_Link}()

"Lock for every access to `_LINKS`."
const _LINK_LOCK = ReentrantLock()

"Longest error text kept per link, so the status stays small."
const _LINK_ERROR_MAX = 100

"Return the link `name`, created as `:idle` when it is new. The caller holds `_LINK_LOCK`."
_link(name::AbstractString, kind::Symbol) = get!(() -> _Link(String(name), kind, :idle, time(), 0.0, "", 0, 0, 0, 0.0), _LINKS, String(name))

"Set the state of `l`. The caller holds `_LINK_LOCK`."
function _set_state!(l::_Link, state::Symbol)
    l.state == state && return nothing
    l.state = state
    l.since = time()
    return nothing
end

"""
Count a successful exchange of the link `name` and set it `:up`.

# Arguments
- `name::AbstractString`: name of the link.

# Keywords
- `kind::Symbol=:request`: what an exchange is; used when the link is new.
"""
function link_ok!(name::AbstractString; kind::Symbol = :request)
    lock(_LINK_LOCK) do
        l = _link(name, kind)
        l.n_ok += 1
        l.last_ok = time()
        _set_state!(l, :up)
    end
    return nothing
end

"""
Count a failed exchange of the link `name`, keep its error text and set it `:down`.

# Arguments
- `name::AbstractString`: name of the link.
- `message::AbstractString`: what went wrong; it is cut to 100 characters.

# Keywords
- `kind::Symbol=:request`: what an exchange is; used when the link is new.
"""
function link_fail!(name::AbstractString, message::AbstractString; kind::Symbol = :request)
    lock(_LINK_LOCK) do
        l = _link(name, kind)
        l.n_fail += 1
        l.last_error = first(String(message), _LINK_ERROR_MAX)
        _set_state!(l, :down)
    end
    return nothing
end

"""
Set the state of the link `name` without counting an exchange.

# Arguments
- `name::AbstractString`: name of the link.
- `state::Symbol`: `:idle`, `:up`, `:down`, `:backoff` or `:unavailable`.

# Keywords
- `kind::Symbol=:request`: what an exchange is; used when the link is new.
- `error::AbstractString=""`: new error text; empty keeps the last one.
"""
function link_state!(name::AbstractString, state::Symbol; kind::Symbol = :request, error::AbstractString = "")
    state in (:idle, :up, :down, :backoff, :unavailable) || throw(ArgumentError("Unknown link state: $state"))
    lock(_LINK_LOCK) do
        l = _link(name, kind)
        isempty(error) || (l.last_error = first(String(error), _LINK_ERROR_MAX))
        _set_state!(l, state)
    end
    return nothing
end

"""
Count a reconnect of the link `name`.

# Arguments
- `name::AbstractString`: name of the link.

# Keywords
- `kind::Symbol=:request`: what an exchange is; used when the link is new.
"""
function link_reconnect!(name::AbstractString; kind::Symbol = :request)
    lock(_LINK_LOCK) do
        _link(name, kind).n_reconnect += 1
    end
    return nothing
end

"""
Set how long the link `name` may go without a successful exchange before it shows `:stale`.

# Arguments
- `name::AbstractString`: name of the link.
- `seconds::Real`: largest age of the last success; `0` turns the check off.

# Keywords
- `kind::Symbol=:request`: what an exchange is; used when the link is new.
"""
function link_expect!(name::AbstractString, seconds::Real; kind::Symbol = :request)
    seconds >= 0 || throw(ArgumentError("Link expect_every must not be negative"))
    lock(_LINK_LOCK) do
        _link(name, kind).expect_every = Float64(seconds)
    end
    return nothing
end

"Forget the link `name`; an unknown name is ignored."
function link_remove!(name::AbstractString)
    lock(_LINK_LOCK) do
        delete!(_LINKS, String(name))
    end
    return nothing
end

"""
Return the links as dictionaries sorted by name, for `health_snapshot`.

Each row has `name`, `kind`, `state`, `since` (seconds), `last_ok` (seconds ago, `-1` = never), `last_error`, `n_ok`, `n_fail` and `n_reconnect`. A `:up` link whose last success is older than `expect_every` shows `:stale`.
"""
function link_snapshot()
    now_ts = time()
    return lock(_LINK_LOCK) do
        rows = Dict{String,Any}[]
        for l in sort!(collect(values(_LINKS)); by = x -> x.name)
            stale = l.state == :up && l.expect_every > 0 && now_ts - (l.last_ok == 0 ? l.since : l.last_ok) > l.expect_every
            push!(
                rows,
                Dict{String,Any}(
                    "name" => l.name,
                    "kind" => string(l.kind),
                    "state" => string(stale ? :stale : l.state),
                    "since" => round(Int, now_ts - l.since),
                    "last_ok" => l.last_ok == 0 ? -1 : round(Int, now_ts - l.last_ok),
                    "last_error" => l.last_error,
                    "n_ok" => l.n_ok,
                    "n_fail" => l.n_fail,
                    "n_reconnect" => l.n_reconnect,
                ),
            )
        end
        rows
    end
end
