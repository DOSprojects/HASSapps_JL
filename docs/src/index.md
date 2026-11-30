# HASSapps_JL

HASSapps_JL is a Julia runtime for writing home automations as real programs. Each automation is an app that reacts to Home Assistant events, state changes, timers and scheduled times, and can also work with other systems such as HTTP services and Modbus devices.

This documentation explains how the runtime is built and how apps start, run and stop. It also covers triggers and events, configuration and secrets, local and remote deployment, and the API reference generated from the source code.

### Contents

- **Runtime Guide**: system boot, app lifecycle, triggers, events, and callback timing.
- **App Configuration**: TOML settings, secrets, local execution, and deployment.
- **API Reference**: exported types and functions generated from Julia docstrings.

## Why HASSapps_JL

The main purpose of HASSapps_JL is to interact with Home Assistant. It is the result of several years of working with different automation tools.

I started a few years ago with the automations built into Home Assistant. These proved very limited and difficult to test. I then switched to Node-RED, which makes it easy to try things out and to build flows quickly, and which has a large community with many ready-made building blocks. However, for larger installations it became very hard to keep an overview, and the flows were not easy to debug. Moreover, I ended up writing large function blocks in JavaScript, which defeated much of the purpose of Node-RED, since the logic was no longer expressed in the visual flow.

Next I moved to AppDaemon, in which apps are written as real code and can be developed in a proper IDE. To avoid repeating the same code in every app, I built a complete framework of my own on top of it. This framework added a great deal of monitoring and backoff and reconnect logic, together with Python integrations for the systems I use. After some time I asked myself whether it was still elegant to keep this framework as a complete layer on top of AppDaemon, particularly since many AppDaemon features, such as the dashboard, were not used at all. In addition, on several occasions I had to hack into the AppDaemon source code itself, which I consider poor practice.

That led to the question of why not build, from the ground up, something that contains only what is needed. With the help of AI agents this has become increasingly practical and easy. The first idea was to do this in native Python. Instead, I decided to use the project as a test case to see how far this approach could be taken in Julia.

### What it is

- A Julia runtime where each automation is an *app*: a Julia type with `initialize!` and `terminate!` hooks that registers callbacks (triggers) for events, state changes, timers, daily times and sun events.
- Integrations are plug-ins. Home Assistant (`hass`) is one of them, next to a simulator (`hass_sim`), an HTTP listener (`http_listen`), an HTTP client (`http_call`) and Modbus (`modbus`). Apps are therefore not tied to Home Assistant.
- One rotating log file per app, health supervision with restarts of stalled apps, and reloading of apps when their files change.
- A project folder (`project/`) with TOML configuration and secrets, separate from the framework (`base/`) that lives in the container.

### Comparison

| | HASSapps_JL | AppDaemon | Node-RED | Home Assistant automations and scripts |
|---|---|---|---|---|
| Language | Julia | Python | Visual flows, JavaScript in function nodes | YAML and Jinja templates |
| Best for | Code-heavy logic, calculations, several systems | Code-heavy logic in Python | Quick flows, glue between systems | Simple rules close to the entities |
| Runs outside Home Assistant | Yes | Yes | Yes | No |
| Version control | Every app and module is its own file in git | Every app is its own file in git | Usually one `flows.json` for all flows, so every change touches the same file | Often one `automations.yaml`, can be split over several files |
| Review | Easy to read | Easy to read | Hard to review as JSON | Easy to read |
| Unit testing of logic | Normal Julia tests | Normal Python tests | Difficult | Difficult |
| Ecosystem and community | Non-existent | Large, established | Large | Largest |

### Pros

- **Real code for real logic.** Loops, types, functions and modules instead of nested conditions. Julia is fast, and good at numerical work such as tolerances, statistics and conversions (see the `step_*` modules).
- **Not only Home Assistant.** The same runtime can listen on HTTP, call HTTP services and read Modbus devices, and an app can combine them.
- **Operations are built in.** Per-app logs with rotation, restart of stalled apps, health data and reload on file change come with the framework.
- **Simulation.** The `hass_sim` integration lets apps run without a Home Assistant instance, which helps development and tests.
- **Clear separation.** Framework in `base/`, your own apps, modules and integrations in `project/`.

### Cons

- **Small ecosystem.** Few examples, few people who know it, and nobody else has already written the app you need. AppDaemon and Node-RED have large communities and many shared examples.
- **Julia is not the common choice for home automation.** Fewer people can read and maintain the apps than Python or YAML.
- **Start-up and compile time.** Julia compiles on first use, so starting the container and loading apps takes longer than starting Python or Node.js.
- **More setup than the built-in tools.** You need a container, a project folder and configuration. For a simple "turn on the light at sunset" rule, a Home Assistant automation is simpler and has a UI.
- **No visual editor.** Node-RED flows are easier to build and understand for people who do not write code.
- **Young project.** Expect changes to the API, and a smaller set of integrations than Home Assistant itself offers.

### When to choose which

- Use a **Home Assistant automation or script** for simple rules on entities. It needs no extra software and is editable in the UI.
- Use **Node-RED** if you prefer visual flows or want quick glue between systems.
- Use **AppDaemon** if you want apps in Python and want the biggest community and the most examples.
- Use **HASSapps_JL** if you want to write the apps in Julia, need calculations or data handling that are awkward in the other tools, or want one runtime for Home Assistant and other systems.

The tools can run side by side. Many installations keep the simple rules in Home Assistant and only move the complex logic to an app.

## Deployment on the NUC

The container runs on the NUC. The image is built there from `_docker/Dockerfile` and started as a Portainer stack.

- The image holds the framework and the Julia packages, not your code. `base/`, `project/`, `log/` and the Julia depot are mounted at runtime, so code and configuration changes need a restart, not a rebuild.
- From the dev PC, run `Deploy Dev to NUC` (uploads `base/`, `project/`, `_docker/`, `Project.toml` and `Manifest.toml`), then restart the container with `HASSapps_JL Container: restart`.
- Deploy settings (`nuc_user`, `nuc_host`, `nuc_root`) are read from the root `secrets.toml`, which is never uploaded. Runtime secrets are in `project/_config/secrets.toml`, which is uploaded because the app needs them.

Details: [Docker installation](3_install_config/docker-installation.md) and [Remote deployment](2_development/remote-deployment.md).

## Credits

HASSapps_JL follows the app model of [AppDaemon](https://appdaemon.readthedocs.io/) by Andrew Cockburn and its contributors: apps are classes with `initialize` and `terminate` hooks that register callbacks for state changes, events, timers and scheduled triggers. The names and ideas (apps, handles, listeners, the plugin settings of an integration) come from that design. So all credits go to the AppDaemon authors for showing how well this approach works with Home Assistant.

HASSapps_JL is an independent project and is not affiliated with AppDaemon or Home Assistant.
