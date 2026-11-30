# Home Assistant packages

Apps publish their results to Home Assistant entities (sensors, helpers) that must exist before an app writes to them. The `hass/` folder generates the Home Assistant configuration that defines these entities, so that the entities of every app are described in one compact, reviewable place instead of being created by hand in the Home Assistant interface.

## Folder layout

```text
hass/
├── source/
│   ├── packager.py            # generator (Python, requires PyYAML)
│   └── a_*/<app>.yaml         # one compact source file per app, grouped like the apps
└── _packages/
    └── <package_name>.yaml    # generated Home Assistant packages
```

- `source/` holds the hand-written configuration. The folder grouping (`a_http`, `a_modbus`, `a_rest`, ...) mirrors `project/apps`, and one file describes the entities of one app.
- `_packages/` holds the generated output. It is loaded by Home Assistant as a [package](https://www.home-assistant.io/docs/configuration/packages/) directory and must not be edited by hand.

## Source file format

A source file has a `package_name` and the `entities`, grouped by Home Assistant domain. The entity name is written without the domain.

```yaml
# Monitor package configuration for Home Assistant.
package_name: hassapps_jl
entities:
  input_text:
    hassapps_jl_cmd: {max: 64, initial: ''}
  binary_sensor:
    hassapps_jl_status: {icon: mdi:state-machine}
```

The generated package `hass/_packages/hassapps_jl.yaml` is:

```yaml
input_text:
  hassapps_jl_cmd:
    max: 64
    initial: ''
template:
- binary_sensor:
  - name: hassapps_jl_status
    unique_id: hassapps_jl_status
    state: '{{ states("binary_sensor.hassapps_jl_status") if has_value("binary_sensor.hassapps_jl_status")
      else none }}'
    icon: mdi:state-machine
```

## Supported domains

| Domain | Generated as | Notes |
|---|---|---|
| `input_boolean`, `input_number`, `input_select`, `input_text`, `input_datetime` | Helper entry under its own domain key | Attributes are filtered by an allow-list; an unknown attribute produces a warning. |
| `sensor`, `binary_sensor` | Entry under `template:` | Gets a `name`, a `unique_id` and a `state` template that mirrors the entity state, or `none` when it has no value. |

For template entities the attributes `icon`, `unit_of_measurement`, `device_class`, `state_class` and `suggested_display_precision` are written as template options. Any other attribute is placed under `attributes` and produces a warning. An unknown domain stops the run with a `ValueError`.

## Running the packager

```bash
python hass/source/packager.py
```

| Option | Meaning |
|---|---|
| `--source <file>` | Generate the package of one source file only. Existing output is kept. |
| `--output <dir>` | Output folder. Default: `hass/_packages`. |
| `--name <package name>` | Package name that overrides the `package_name` of the source file. |

A full run first validates all source files, and only then deletes the existing `*.yaml` files in the output folder and writes the new ones. A faulty source file therefore never leaves an empty output folder.

## Using the packages in Home Assistant

1. Copy or mount `hass/_packages` into the Home Assistant configuration folder.
2. Enable packages in `configuration.yaml`:

   ```yaml
   homeassistant:
     packages: !include_dir_named _packages
   ```

3. Check the configuration and restart Home Assistant.

The entities then exist, and the apps can write to them. The monitor package `hassapps_jl` defines the status sensor and the command helper used by the Home Assistant integration (see `[integrations.hass].monitor` in [Project configuration](../3_install_config/project-configuration.md)).
