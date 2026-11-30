# Repository ownership

```text
.
├── base/                   # Framework, built-in integrations and modules
│   ├── core/                 # Framework core (time_util is a nested module of the core)
│   ├── integrations/         # Built-in integrations (hass, mqtt, modbus, ...)
│   └── modules/              # Built-in modules (shared code, e.g. steps)
├── hass/                   # Home Assistant packages
│   ├── source/               # Package source configs (a_*/*.yaml) and packager.py
│   └── _packages/            # Generated Home Assistant packages
├── project/                # User Project
│   ├── _config/              # Project TOML and local secrets
│   ├── apps/                 # User apps
│   ├── integrations/         # User integrations
│   └── modules/              # User modules (e.g. energy, almanak)
├── log/                    # Local runtime logs
│   └── applog/               # per app logs
├── test/                   # Framework test apps
├── scripts/                # Development helper python scripts 
└── docs/                   # Local documentation source and output

```

The Docker image contains Julia, the package environment, and `base/`.
Local Compose mounts `base/`, `project/`, and `log/`, so development changes are visible without rebuilding the image.

