# Secrets

`project/_config/secrets.toml` supplies values referenced by configuration:

```toml
app_port = 5051
ha_token = "..."
```

A configuration value can reference a secret:

```toml
[integrations.hass]
token = { secret = "ha_token" }
```

Secrets are resolved before apps start. Missing referenced secrets stop startup with an explicit error.

Deployment settings such as `nuc_user`, `nuc_host`, and `nuc_root` are not project secrets. They live in `secrets.toml` in the repository root (template: `secrets.example.toml`), which stays on the dev PC and is never uploaded to the NUC. Do not confuse it with `project/_config/secrets.toml`.
