# API Reference

The reference is generated from the docstrings in the source, one page per source file, grouped by module. Every page lists the types, constants and functions of its file, including the internal ones (leading `_`). The header docstring of a file is shown with the module page.

| Module | Source | Purpose |
|--------|--------|---------|
| `HA_Core` | `base/core/` | Engine, event bus, apps, triggers, monitor, logging and project store. |
| `Hass` | `base/integrations/hass/` | Home Assistant websocket and REST client. |
| `HassSim` | `base/integrations/hass_sim/` | In-memory Home Assistant stand-in for tests and simulation. |
| `HttpListen` | `base/integrations/http_listen/` | HTTP endpoints that fire engine events. |
| `HttpCall` | `base/integrations/http_call/` | Outbound HTTP requests, as functions and as pipeline steps. |
| `Modbus` | `base/integrations/modbus/` | Modbus TCP client with retries, reconnect backoff and a write queue. |
| `Mqtt` | `base/integrations/mqtt/` | MQTT client that turns messages on registered topics into engine events. |
| `Steps` | `base/modules/steps/` | Pipeline steps for value conversion and filtering. |
| `Sun` | `base/modules/sun/` | Sunrise and sunset times and the `TrigSun` trigger. |
