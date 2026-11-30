"""OAuth2 demo app against the public Duende IdentityServer demo.

Gets a token with the `client_credentials` grant through the `OAuth` integration and calls the protected `/api/test`
endpoint on a timer. A `401` invalidates the token so the next call refreshes it. The demo client (`m2m` / `secret`, scope
`api`) is public, so nothing secret is stored; the tokens are kept in `project/_config/tokens/duende_demo.json`.

Needs `"oauth2"` and `"http_call"` in `[integrations].core` of `project.toml`.

# Lifecycle
- `initialize!`: create the OAuth session and register the poll timer.
- `on_poll`: call the API with a valid token and log the claims it returns.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Demo app: OAuth2 client credentials and a Bearer call with `HttpCall`.
using .HA_Core
import .HA_Core: app_config, initialize!

"""
Demo app that polls a protected API.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppExampleOAuth2 <: AbstractApp
    ctx::AppContext
end

"Static configuration of the app: log file and level, and the OAuth `provider`, the `api` URL and the poll timer in s."
app_config(::Type{AppExampleOAuth2}) = AppConfig(
    log_file = "/applog/oauth2_demo.log",
    log_level = "INFO",
    settings = (;
        provider = (; token_url = "https://demo.duendesoftware.com/connect/token", client_id = "m2m", client_secret = "secret", scopes = ["api"]),
        api = "https://demo.duendesoftware.com/api/test",
        poll = (; offset = 2, interval = 300),
    ),
)

"Create the OAuth session, keep it in `ctx.state[:oauth]` and register the poll timer."
function initialize!(app::AppExampleOAuth2)
    ctx = context(app)
    cfg = ctx.config.settings
    provider = OAuth.Provider(; cfg.provider...)
    path = joinpath(ctx.store.project_root, "project", "_config", "tokens", "duende_demo.json")
    ctx.state[:oauth] = OAuth.Session(provider, path)
    add_handle!(app, "poll", TrigEvery(cfg.poll.offset, cfg.poll.interval), on_poll)
end

"""
Call the API with a Bearer token and log the number of claims. A `401` invalidates the token; any failure is logged and the
next timer run tries again.
"""
function on_poll(app, _)
    ctx = context(app)
    session = ctx.state[:oauth]
    try
        isempty(session.access) && OAuth.client_credentials!(session)
        result = HttpCall.request("GET", ctx.config.settings.api; headers = ["Authorization" => OAuth.authorization(session)], timeout = 8)
        @info("OAuth2 demo call ok", claims = length(result.data))
    catch error
        hasproperty(error, :status) && error.status == 401 && OAuth.invalidate!(session)
        @warn("OAuth2 demo call failed", reason = first(sprint(showerror, error), 300))
    end
end

