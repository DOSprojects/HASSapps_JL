# Project overview

The `project/` folder contains everything that is specific to one installation: the configuration, the apps and the shared modules. The framework in `base/` never refers to it by name; which modules and apps run is decided only by `project/_config/project.toml` and `project/_config/apps.toml`.

## Modules

Modules are shared code, one Julia module each. They are loaded in the order listed in `[modules].project` of `project.toml`.

| Module | Purpose |
|---|---|
| `Energy` | Energy measurements for the energy controller: runtime settings, command-helper mapping, lazy metric snapshots, topology telemetry and quarter-hour peak prediction. |
| `Solar` | Solar helper functions (see its API page). |
| `Almanak` | Astronomical almanac calculations used by the almanac app. |

## Apps

Apps are listed in `apps = [...]` of `apps.toml`. Apps marked as inactive are present in the repository but commented out.

| App | Status | Description |
|---|---|---|
| `a_http/pws.jl` | active | Personal weather station app. |
| `a_http/openmeteo.jl` | active | Open-Meteo weather and air-quality app. |
| `a_mqtt/dsmr.jl` | active | DSMR smart-meter MQTT app. |
| `a_modbus/solis.jl` | active | Solis hybrid-inverter Modbus app. |
| `a_nosort/astro_almanak.jl` | active | Astronomical almanac app. |
| `a_device/devices.jl` | active | Configured pond devices and wind-based controller. |
| `a_nosort/server_stats.jl` | active | Docker and host statistics app. |
| `a_controller/energy_controller.jl` | active | Energy controller: settings and quarter-hour peak telemetry. |
| `a_modbus/enovates.jl` | inactive | Enovates EV charger Modbus app. |
| `a_demo/example1.jl` | inactive | Trigger and Home Assistant integration example. |
| `a_demo/example2.jl` | not listed | Home Assistant simulation example. |
| `a_demo/example_hass.jl` | inactive | Home Assistant entity and trigger example. |
| `a_demo/example_pyllant.jl` | inactive | Dump of all entities of one Home Assistant integration. |

The entities that the apps write to are defined in the [Home Assistant packages](../6_hass_packages/hass-packages.md). The pages in this section document the modules and apps from their source docstrings.
