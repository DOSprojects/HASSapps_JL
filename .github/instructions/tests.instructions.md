---
applyTo: "test/**"
---

# Tests

- Run each test file in a fresh Julia session. Including a module twice fails with `Module startup already registered`.
- App tests stub `Hass` with `test/hass_stub.jl`.
- Tests that include the real `hass.jl` load `steps` first.
- `runtests.jl` does not run `hass_test.jl` (real Home Assistant) or `hass_sim_test.jl` (mock server). Run them separately after touching the Hass module.
- Add tests only for behaviour the change introduces or fixes, in the existing test file for that module.
