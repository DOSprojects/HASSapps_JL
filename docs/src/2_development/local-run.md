# Local run

Use the VS Code task `Run HASSapps_JL: separate CMD`, or run:

```text
julia --project=. base/HASSapp.jl
```

The development container uses the same mounted `base/`, `project/`, and `log/` directories as the local Compose setup.

Use `Ctrl+C` for graceful shutdown.
The console shows startup, running, and stopped messages.
Detailed engine logs are written to `log/main.log`; app logs are written under the configured app log paths.
