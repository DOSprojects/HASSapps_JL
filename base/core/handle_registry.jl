"""
Trigger handle registry.

Keeps the trigger handles of an app in `AppContext.handles`, one per unique key. A handle pairs a trigger with the callback registration made for it (listener, timer, schedule or task), so it can be cancelled later.

Functions:
- `add_handle!`: register a trigger and callback under a key. An existing handle with the same key is replaced.
- `delete_handle!`: cancel and remove one handle.
- `delete_all_handles!`: cancel and remove every handle of an app; the lifecycle calls it when an app stops or reloads.

The creating and cancelling of the underlying timers and listeners is done by `_create_handle` and `_cancel_handle` in `triggers.jl`.
"""

# =============================================================================
# HANDLES
# =============================================================================

"""
Register `cb(app, data)` for trigger `trig` under `key`. An existing handle with the same key is replaced.

# Arguments
- `app::AbstractApp`: owning app.
- `key::String`: name of the handle, unique per app.
- `trig::AbstractTrigger`: when the callback runs, e.g. `TrigEvent("ping")`.
- `cb::Function`: called as `cb(app, data)`; `data` is the event payload, empty for timers.

# Returns
The new internal handle.
"""
function add_handle!(app::AbstractApp, key::String, trig::AbstractTrigger, cb::Function)
    ctx = context(app)
    h = _TriggerHandle(key, trig, _create_handle(app, trig, cb))
    old = get(ctx.handles, key, nothing)
    ctx.handles[key] = h
    old === nothing || _cancel_handle(app, old.trig, old.handle)
    return h
end

"""
Cancel and remove the handle `key`. Unknown keys are ignored.

# Arguments
- `app::AbstractApp`: owning app.
- `key::String`: name of the handle.
"""
function delete_handle!(app::AbstractApp, key::String)
    ctx = context(app)
    h = get(ctx.handles, key, nothing)
    h === nothing && return nothing
    _cancel_handle(app, h.trig, h.handle)
    delete!(ctx.handles, key)
    return nothing
end

"""
Cancel every handle of the app. All are tried, then the first error is rethrown.

# Arguments
- `app::AbstractApp`: owning app.
"""
function delete_all_handles!(app::AbstractApp)
    first_error = nothing
    for key in collect(keys(context(app).handles))
        try
            delete_handle!(app, key)
        catch e
            first_error === nothing && (first_error = e)
        end
    end
    first_error === nothing || throw(first_error)
    return nothing
end
