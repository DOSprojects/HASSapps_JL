# Remote deployment

Deployment scripts run on the development machine over SSH:

```text
clear_apps.py --yes
copy2nuc.py
restart_container.py 430_hassapps_jl
```

`clear_apps.py` removes the remote `base/` and `project/` contents.
Use it only when a clean copy is intended.
`copy2nuc.py` then uploads the current `base/` and `project/`, including `project/_config/secrets.toml`.

The remote root and SSH settings are read from the root `secrets.toml`, which is never uploaded.
The NUC must already have the Docker image or Compose deployment expected by the restart task.
