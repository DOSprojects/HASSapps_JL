# HASSapps_JL

HASSapps_JL is a Julia runtime for writing home automations as real programs. Each automation is an app that reacts to Home Assistant events, state changes, timers and scheduled times, and can also work with other systems such as HTTP services and Modbus devices.

- Each automation is an *app*: a Julia type with `initialize!` and `terminate!` hooks that registers callbacks for events, state changes, timers, daily times and sun events.
- Integrations are plug-ins: Home Assistant (`hass`), a simulator (`hass_sim`), an HTTP listener (`http_listen`), an HTTP client (`http_call`) and Modbus (`modbus`).
- One rotating log file per app, health supervision with restarts of stalled apps, and reloading of apps when their files change.

The framework (`base/`) ships in the Docker image. Your apps, modules, integrations and configuration stay in `project/`.

## Why HASSapps_JL

The main purpose of HASSapps_JL is to interact with Home Assistant. It is the result of several years of working with different automation tools.

I started a few years ago with the automations built into Home Assistant. These proved very limited and difficult to test. I then switched to Node-RED, which makes it easy to try things out and to build flows quickly, and which has a large community with many ready-made building blocks. However, for larger installations it became very hard to keep an overview, and the flows were not easy to debug. Moreover, I ended up writing large function blocks in JavaScript, which defeated much of the purpose of Node-RED, since the logic was no longer expressed in the visual flow.

Next I moved to AppDaemon, in which apps are written as real code and can be developed in a proper IDE. To avoid repeating the same code in every app, I built a complete framework of my own on top of it. This framework added a great deal of monitoring and backoff and reconnect logic, together with Python integrations for the systems I use. After some time I asked myself whether it was still elegant to keep this framework as a complete layer on top of AppDaemon, particularly since many AppDaemon features, such as the dashboard, were not used at all. In addition, on several occasions I had to hack into the AppDaemon source code itself, which I consider poor practice.

That led to the question of why not build, from the ground up, something that contains only what is needed. With the help of AI agents this has become increasingly practical and easy. The first idea was to do this in native Python. Instead, I decided to use the project as a test case to see how far this approach could be taken in Julia.

Full documentation: https://dosprojects.github.io/HASSapps_JL/. To build it locally, run `julia --pkgimages=no --project=docs docs/make.jl` (output in `docs/build_local/`). The docs index explains the runtime, app lifecycle, configuration and deployment, and includes a comparison with AppDaemon, Node-RED and Home Assistant automations.

## Run on the NUC

The app runs in a Docker container on the NUC. The docs index describes the deployment; details are in `docs/src/3_install_config/docker-installation.md`.

Runtime mounts:

```text
base    -> /app/base
project -> /app/project
log     -> /app/log
```

Mounted `base/` and `project/` changes are visible without rebuilding the image. Restart the container after changing Julia code:

```text
docker restart 430_hassapps_jl
```

Add apps under `project/apps/`. Add project integrations under `project/integrations/` and project modules under `project/modules/`. Copy the example files in `project/_config/` when creating a new project. `copy2nuc.py` uploads `project/_config/secrets.toml` to the NUC because the app needs it at runtime; keep the local file protected.

Remote deployment scripts read `nuc_user`, `nuc_host`, and `nuc_root` from `secrets.toml` in the repository root (template: `secrets.example.toml`); this file is never uploaded. Run `clear_apps.py --yes` before `copy2nuc.py` when a clean remote copy is required.

Run Julia tests without Docker:

```text
julia --pkgimages=no --project=. test/runtests.jl
```

## Credits

HASSapps_JL follows the app model of AppDaemon by Andrew Cockburn and its contributors: apps are classes with initialize and terminate hooks that register callbacks for state changes, events, timers and scheduled triggers. The names and ideas (apps, handles, listeners, the plugin settings of an integration) come from that design. So all credits go to the AppDaemon authors for showing how well this approach works with Home Assistant.

HASSapps_JL is an independent project and is not affiliated with AppDaemon or Home Assistant.

## License

MIT. See [LICENSE](LICENSE).