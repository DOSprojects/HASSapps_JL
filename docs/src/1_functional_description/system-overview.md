# System overview

HA_Core is a small event-driven runtime. The container owns Julia and the framework under `base/`; user code lives under `project/`.

## Runtime layers

```text
HASSapp.jl
  |
  ├── HA_Core module
  ├── event engine
  ├── built-in integrations under base/integrations/
  ├── built-in modules under base/modules/
  ├── TOML configuration and secrets
  ├── project integrations under project/integrations/
  ├── project modules under project/modules/
  └── user apps under project/apps/
```

The runtime has four important layers:

1. **Entrypoint** loads configuration, secrets, core code, modules, integrations, and apps.
2. **Project store** resolves paths and secret references.
3. **Engine** owns apps, event channels, listeners, timers, and file watching.
4. **Apps** register callbacks through handles and keep their own state in `AppContext`.

## Startup sequence

`base/HASSapp.jl` performs startup in this order:

1. Parse `project/_config/project.toml`.
2. Parse `project/_config/secrets.toml`.
3. Resolve values written as `{ secret = "name" }`.
4. Create `ProjectStore` and `Engine`.
5. Load built-in modules.
6. Load project modules selected by configuration.
7. Create the configured log directory and main logger.
8. Log `Engine startup`.
9. Discover every Julia file under the configured app directory.
10. Construct each app and run its `initialize!` method.
11. Start the engine event loop.

An app is therefore fully initialized before the event loop begins, but its timers start when each handle is registered during `initialize!`.

## Event flow

```text
external source or timer
          |
          v
      Event channel
          |
          v
   matching listeners
          |
          v
 callback dispatched in task
          |
          v
      app logger
```

The engine does not call every app for every event. It compares each event with registered triggers and dispatches only matching listeners.

## Shutdown sequence

Press `Ctrl+C` in the development command window. The entrypoint converts the interrupt into a handled exception and then:

1. Stops the engine loop.
2. Stops every running app.
3. Calls each app's `terminate!` hook.
4. Cancels registered handles.
5. Closes each app logger.
6. Logs `Engine shutdown`.
7. Closes the engine event channel.

Directly closing the command window can terminate Julia before this sequence runs. Use `Ctrl+C` for graceful shutdown.
