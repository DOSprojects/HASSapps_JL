"""
OAuth2 token management for outbound API calls.

Standalone: it needs only `HTTP` and `JSON3`, no engine, and keeps no global state. It is not included by `_core.jl`;
include this file where it is needed. A [`Session`](@ref) owns the tokens of one provider, keeps them in a JSON file so a
restart does not need a new login, and hands out a valid access token, refreshing it when it is about to expire.

Supported grants: `client_credentials`, the device flow (`device_login!`) and `refresh_token`. A refresh token that the
provider rotates is written to the file at once. Providers that do not follow standard OAuth2 are out of scope.

# Usage
```julia
provider = OAuth.Provider(; token_url = "https://demo.duendesoftware.com/connect/token", client_id = "m2m", client_secret = "secret", scopes = ["api"])
session = OAuth.Session(provider, "project/_config/tokens/demo.json")
OAuth.client_credentials!(session)
headers = ["Authorization" => OAuth.authorization(session)]
```

# Functions
- `client_credentials!`: get tokens without a user.
- `device_login!`: first login of a user on another device; the tokens are kept for `token!`.
- `token!`: return a valid access token, refreshing it when needed.
- `authorization`: `"Bearer <token>"` for a request header.
- `invalidate!`: force a refresh at the next `token!`, e.g. after a 401.
"""
module OAuth

using HTTP
using JSON3

export Provider, Session, OAuthError, client_credentials!, device_login!, token!, authorization, invalidate!

# =============================================================================
# TYPES
# =============================================================================

"Error from the provider or the token flow; `code` is the OAuth error code (`invalid_grant`, `expired_token`, ...) or `http_<status>`."
struct OAuthError <: Exception
    code::String
    message::String
end

Base.showerror(io::IO, e::OAuthError) = print(io, "OAuthError(", e.code, "): ", e.message)

"""
Settings of one OAuth2 provider.

# Fields
- `token_url::String`: token endpoint.
- `client_id::String`, `client_secret::String`: client credentials; the secret may be empty.
- `scopes::Vector{String}`: scopes to request; add `offline_access` when the provider needs it for a refresh token.
- `device_url::String`: device authorization endpoint, only for `device_login!`.
- `skew::Float64`: seconds before the expiry at which a token counts as expired.
"""
Base.@kwdef struct Provider
    token_url::String
    client_id::String
    client_secret::String = ""
    scopes::Vector{String} = String[]
    device_url::String = ""
    skew::Float64 = 60.0
end

"""
Tokens of one provider, kept in memory and in `path`. Every access holds `lock`; the tokens never appear in `show`.

# Fields
- `provider::Provider`: provider settings.
- `path::String`: JSON file with the tokens.
- `access::String`, `refresh::String`: current tokens, empty when unknown.
- `expires_at::Float64`: Unix time at which the access token expires.
"""
mutable struct Session
    provider::Provider
    path::String
    lock::ReentrantLock
    access::String
    refresh::String
    expires_at::Float64
end

Base.show(io::IO, s::Session) = print(io, "OAuth.Session(", s.provider.token_url, ")")

"Create a session and load the tokens from `path` when it exists; a file that cannot be read is an error."
function Session(provider::Provider, path::AbstractString)
    s = Session(provider, String(path), ReentrantLock(), "", "", 0.0)
    if isfile(s.path)
        saved = JSON3.read(read(s.path, String))
        s.access = String(get(saved, :access_token, ""))
        s.refresh = String(get(saved, :refresh_token, ""))
        s.expires_at = Float64(get(saved, :expires_at, 0.0))
    end
    return s
end

# =============================================================================
# TOKEN ENDPOINT
# =============================================================================

"Write the tokens to a temporary file and rename it, so a crash never leaves a half-written file."
function _save(s::Session)
    mkpath(dirname(abspath(s.path)))
    tmp = s.path * ".tmp"
    write(tmp, JSON3.write((; access_token = s.access, refresh_token = s.refresh, expires_at = s.expires_at)))
    mv(tmp, s.path; force = true)
    return nothing
end

"POST a form to `url` and return the decoded JSON object; an error response throws `OAuthError`."
function _post(url::AbstractString, form::AbstractDict)
    response = HTTP.post(
        String(url),
        ["Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"],
        HTTP.URIs.escapeuri(form);
        status_exception = false,
        connect_timeout = 10,
        request_timeout = 15,
    )
    text = String(copy(response.body))
    data = try
        JSON3.read(text)
    catch
        nothing
    end
    if response.status >= 300
        code = data isa JSON3.Object && haskey(data, :error) ? String(data.error) : "http_$(response.status)"
        message = data isa JSON3.Object && haskey(data, :error_description) ? String(data.error_description) : first(text, 200)
        throw(OAuthError(code, message))
    end
    data isa JSON3.Object || throw(OAuthError("invalid_response", "The token endpoint did not answer with a JSON object"))
    return data
end

"Form fields with the client credentials and scopes of the provider added to `extra`."
function _form(p::Provider, extra::Pair...)
    form = Dict{String,String}("client_id" => p.client_id)
    isempty(p.client_secret) || (form["client_secret"] = p.client_secret)
    isempty(p.scopes) || (form["scope"] = join(p.scopes, " "))
    for (k, v) in extra
        form[k] = v
    end
    return form
end

"Store a token response. A response without a new refresh token keeps the old one."
function _apply!(s::Session, data)
    haskey(data, :access_token) || throw(OAuthError("invalid_response", "The token response has no access_token"))
    s.access = String(data.access_token)
    haskey(data, :refresh_token) && (s.refresh = String(data.refresh_token))
    s.expires_at = time() + Float64(get(data, :expires_in, 3600))
    _save(s)
    return nothing
end

# =============================================================================
# GRANTS
# =============================================================================

"Get tokens with the `client_credentials` grant. Needs no user; such providers usually give no refresh token, so `token!` repeats this grant when the token expires."
function client_credentials!(s::Session)
    lock(s.lock) do
        _apply!(s, _post(s.provider.token_url, _form(s.provider, "grant_type" => "client_credentials")))
    end
    return nothing
end

"""
First login with the device flow: ask the provider for a code, call `notify(info)` so the user can enter it on another
device, then poll until the user agrees, the code expires or the user refuses.

# Arguments
- `s::Session`: session of a provider with `device_url`.

# Keywords
- `notify`: called once with `(; user_code, verification_uri, verification_uri_complete, expires_in)`; print or send it to the user.
- `timeout::Real=Inf`: seconds after which the wait stops with `OAuthError("timeout", ...)`.
"""
function device_login!(s::Session; notify = info -> nothing, timeout::Real = Inf)
    p = s.provider
    isempty(p.device_url) && throw(OAuthError("config", "The provider has no device_url"))
    d = _post(p.device_url, _form(p))
    notify((;
        user_code = String(d.user_code),
        verification_uri = String(get(d, :verification_uri, get(d, :verification_url, ""))),
        verification_uri_complete = String(get(d, :verification_uri_complete, "")),
        expires_in = Float64(get(d, :expires_in, 0)),
    ))
    interval = Float64(get(d, :interval, 5))
    deadline = min(time() + Float64(get(d, :expires_in, 600)), time() + timeout)
    while time() < deadline
        sleep(interval)
        try
            form = _form(p, "grant_type" => "urn:ietf:params:oauth:grant-type:device_code", "device_code" => String(d.device_code))
            lock(s.lock) do
                _apply!(s, _post(p.token_url, form))
            end
            return nothing
        catch e
            e isa OAuthError || rethrow()
            e.code == "authorization_pending" && continue
            e.code == "slow_down" && (interval += 5; continue)
            rethrow()
        end
    end
    throw(OAuthError("timeout", "No login before the device code expired"))
end

"Refresh the access token; the caller holds the lock. Without a refresh token a client with a secret repeats `client_credentials`."
function _refresh!(s::Session)
    if isempty(s.refresh)
        isempty(s.provider.client_secret) && throw(OAuthError("no_token", "No refresh token; log in first"))
        data = _post(s.provider.token_url, _form(s.provider, "grant_type" => "client_credentials"))
    else
        data = _post(s.provider.token_url, _form(s.provider, "grant_type" => "refresh_token", "refresh_token" => s.refresh))
    end
    _apply!(s, data)
    return nothing
end

# =============================================================================
# ACCESS
# =============================================================================

"""
Return a valid access token. The token is refreshed when it expires within `provider.skew` seconds; concurrent callers wait
for one refresh. A failed refresh throws `OAuthError` and keeps the saved refresh token, so the next call tries again.
"""
function token!(s::Session)
    lock(s.lock) do
        isempty(s.access) || s.expires_at - time() > s.provider.skew || _refresh!(s)
        isempty(s.access) && _refresh!(s)
        return s.access
    end
end

"Return the value of an `Authorization` header: `\"Bearer <token>\"`."
authorization(s::Session) = "Bearer " * token!(s)

"Mark the access token as expired, so the next `token!` refreshes it; use it after a `401`."
function invalidate!(s::Session)
    lock(s.lock) do
        s.expires_at = 0.0
    end
    return nothing
end

end # module OAuth
