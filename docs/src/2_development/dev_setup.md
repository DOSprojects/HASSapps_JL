# Development setup (Julia on Windows)

## Installing Julia

1. Uninstall any old Julia (Settings → Apps), and remove leftover folders such as `%LOCALAPPDATA%\Programs\Julia-*`.
   Back up `%USERPROFILE%\.julia\config\startup.jl` if you have one.
2. Install juliaup:

   ```text
   winget install --id 9NJNWW8PVKMN -e
   ```

3. In a new terminal:

   ```text
   juliaup add release
   juliaup default release
   julia --version
   ```

4. Install the project packages:

   ```text
   cd D:\prj\dev_pc\hassapps_jl
   julia --project -e "using Pkg; Pkg.instantiate()"
   ```

5. In VS Code, run `Julia: Restart Language Server`.
   Set `julia.executablePath` only if autodetection fails.

## Problem: "Ongeldige installatiekopie" (0xc0e90002)

### Symptom

`julia.exe` shows a "Bad Image" dialog for compiled package files, for example:

```text
C:\Users\<user>\.julia\compiled\v1.13\Compat\GSFWK_xxxxx.dll is not designed to run on Windows or it contains an error. Error status 0xc0e90002.
```

### Cause

Windows 11 **Smart App Control** was set to *On*.
Julia compiles packages into native `.dll` files (package images) in `~\.julia\compiled`.
These files are unsigned, so Smart App Control blocks them.
A reinstall of Julia does not help.
The firewall and Defender are not involved: Protection history showed no blocked items.

### Options and consequences

| Option | Consequence |
|---|---|
| Turn Smart App Control **off** | Everything works at full speed. It **cannot be turned on again** without resetting or reinstalling Windows. Defender, SmartScreen and the firewall remain active. |
| Keep it on, run Julia with `--pkgimages=no` | Reversible. No unsigned `.dll` files are created. Package loading is slower. Packages with their own binary `.dll` files (JLL artifacts) might still be blocked. |
| Use WSL2 (Ubuntu) | Smart App Control does not apply. Needs a Linux setup, the VS Code WSL extension, and the project preferably inside the Linux file system. Tasks must be adapted to Linux. |
| Use another machine or a VM | Works, but is less convenient. |

### Chosen solution

Keep Smart App Control on and use `--pkgimages=no`. It was tested and works without blocked-file popups.

Steps taken:

1. Remove the blocked cache:

   ```text
   rmdir /s /q "%USERPROFILE%\.julia\compiled"
   ```

2. Set the user environment variable (effective in new terminals):

   ```text
   setx JULIA_PKG_PRECOMPILE_AUTO 0
   ```

3. In `.vscode/settings.json` the workspace uses:

   ```json
   "julia.additionalArgs": ["--pkgimages=no"],
   "terminal.integrated.env.windows": { "JULIA_PKG_PRECOMPILE_AUTO": "0" }
   ```

4. Every `julia` command in `.vscode/tasks.json` contains `--pkgimages=no`.
5. When running Julia manually, use:

   ```text
   julia --pkgimages=no --project=. base\HASSapp.jl
   ```

### Fallback

If a package still gets blocked, switch to WSL2 or turn Smart App Control off.
After changing the setting, delete `~\.julia\compiled` and run `Pkg.precompile()` again.
