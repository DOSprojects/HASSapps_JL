https://techytok.com/julia-vscode/
https://techytok.com/from-zero-to-julia-using-docker/#create-a-julia-container
https://oneuptime.com/blog/post/2026-02-08-how-to-containerize-a-julia-application-with-docker/view

# Docker installation

HASSapps_JL can run in a container, built from `_docker/Dockerfile` on the run system and started as a `Portainer` stack.

## What the image contains

- Base image `julia:1.13.3-trixie`.
- The known dependencies (HTTP, JSON3, TimeZones, Revise, MQTTClient), installed and precompiled at build time from `Project.toml` and `Manifest.toml` into the read-only depot `/baked`. The container starts fast and offline.
- No application code: `base/`, `project/` and `log/` are mounted as volumes.
- Entrypoint script: runs `Pkg.instantiate()` on every start, then `julia --project=/app /app/base/HASSapp.jl`. When nothing changed this takes about a second; when a library was added, only the missing packages are downloaded into the writable depot `/depot`.

### Julia depots

`JULIA_DEPOT_PATH=/depot:/baked`. Julia installs into the first entry and reads from all entries.

- `/baked`: inside the image, filled at build time.
- `/depot`: a volume (`./julia_depot`) that holds libraries added after the image was built, including their precompile cache. It can be deleted at any time; the entrypoint re-downloads what is missing.

Do not mount a volume over `/baked` or over the default `/root/.julia` of an image that was filled at build time: an empty host folder hides the baked content.

### Project.toml and Manifest.toml

- `Project.toml` lists the direct dependencies.
- `Manifest.toml` pins the exact version of every package, including indirect ones. Without it a rebuild may install different versions than the ones tested on the dev system.
- Copying both from Windows to Linux is fine: Pkg downloads the correct binary artifacts for the platform. Dev system and container must use the same Julia minor version (1.13).
- The file names are case sensitive on Linux: `Project.toml` and `Manifest.toml`. Do not confuse `Project.toml` (Julia) with `project/_config/project.toml` (application configuration).

### Which libraries are precompiled

`Pkg.precompile()` without arguments precompiles everything in `Project.toml` and `Manifest.toml`, including indirect dependencies. There is no list to maintain: a library added with `Pkg.add` is included automatically.

`Project.toml` contains:

- `HTTP`, `JSON3`, `TimeZones`, `Revise`, `MQTTClient`: used by the current code.
- `LoggingExtras`: file and rotating loggers for `log/`.
- `StructTypes`: typed JSON3 structs.
- `PrecompileTools`: to precompile typical calls of the framework once `base` is a package.
- `MQTTClient`: MQTT client of the `mqtt` module. Its precompile workload opens a unix socket in `/tmp`, which fails on Windows, so it is precompiled only in the Linux image. On the Windows dev system add or update it with `JULIA_PKG_PRECOMPILE_AUTO=0`, and do not load the `mqtt` module there.

Standard libraries (`Dates`, `TOML`, `Sockets`, `Logging`, `UUIDs`, `InteractiveUtils`) ship with Julia and need no entry. Keep dev-only packages (`Documenter`, `Test`) out of this `Project.toml`; use `docs/Project.toml` for Documenter.

Not included:

- Modbus: `Modbus.jl` is not in the General registry. Check alternatives (e.g. `LibModbus`) or implement over `Sockets`.

Code in `base/` is `include`d, so it is not precompiled and is compiled on every start. Making it a package and adding `PrecompileTools` workloads fixes that.

[deps]
HTTP = "cd3eb016-35fb-5094-929b-558a96fad6f3"
JSON3 = "0f8b85d8-7281-11e9-16c2-39a750bddbf1"
LoggingExtras = "e6f89c97-d47a-5376-807f-9c37f3926c36"
MQTTClient = "985f35cc-2c3d-4943-b8c1-f0931d5f0959"
PrecompileTools = "aea7be01-6a6a-4083-8856-8a6e6704d82a"
Revise = "295af30f-e4ad-537b-8983-00126c2a3abe"
StructTypes = "856f2bd8-1eba-4b0a-8007-ebc267875bd4"
TimeZones = "f269a46b-ccf7-5d73-abea-4c690281aa53"

### Adding a library later

1. On the dev system: `Pkg.add("X")`. This updates `Project.toml` and `Manifest.toml`.
2. Copy both files to the run system.
3. Restart the container. The entrypoint installs the new package into `/depot` (needs outbound internet once).
4. Optional: rebuild the image now and then so the extra libraries are baked in, then empty `julia_depot`.

## Docker run system

### Directory layout on the run system

For a local image build on the system running the docker containers, use this layout:

```text
docker/athome/
...
├── 430_hassapps_jl/
│   ├── _docker/
│   │   ├── Dockerfile
│   │   └── entrypoint.sh
│   ├── base/
│   │   ├── core/
│   │   ├── integrations/
│   │   └── modules/
│   ├── project/
│   │   ├── config/
│   │   ├── apps/
│   │   ├── integrations/
│   │   └── modules/
│   ├── log/
│   │   └── applog/
│   ├── julia_depot/
│   ├── Project.toml
│   └── Manifest.toml
...
```

### Volumes

- `./_docker`: contains the files to build the container.
- `./base`: the framework code, so a code change needs only a restart, not an image rebuild (TODO: to be verified).
- `./project`: your configuration, secrets, apps, project integrations and project modules.
- `./log`: the main log and the app logs.
- `./julia_depot`: writable Julia depot `/depot` for libraries added after the image build. Keep it on a local disk, not a network share. Created empty; Docker creates it as root if missing.
- `./Project.toml` and `./Manifest.toml`: mounted over `/app/Project.toml` and `/app/Manifest.toml`, so a library change needs only a restart.

Copy complete `base/` and `project/` directory from the dev system.
The `log/` directory can be empty, the log files are created by the app (TODO: also the subfolders?).
The `secrets.toml` file is required at runtime, but it contains credentials and must be protected from public access. 
Copy `Project.toml` and `Manifest.toml` from the dev system.

Mount the two files, not the `/app` directory: `/app` also contains `base`, `project` and `log` mounts.

## Build the container

The `Dockerfile`, `Project.toml` and `Manifest.toml` are required for the image build. Afterwards only the mounted files are needed at runtime.

### Dockerfile

```dockerfile
FROM julia:1.13.3-trixie
ENV JULIA_DEPOT_PATH=/depot:/baked
WORKDIR /app
COPY Project.toml Manifest.toml ./
RUN JULIA_DEPOT_PATH=/baked julia --project=/app -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'
COPY _docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
```

Keep the `COPY Project.toml Manifest.toml` layer before any other `COPY`: Docker then re-runs the package install only when those files change.

Build the image on the run system itself. The precompile cache is tied to the CPU target; when building on another machine add `JULIA_CPU_TARGET=generic` to the `RUN` line.

### `_docker/entrypoint.sh`

```sh
#!/bin/sh
set -e

julia --project=/app -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'

exec julia --project=/app /app/base/HASSapp.jl
```

Save the file with LF line endings, or the script fails on Linux.

### Build process

```text
cd /var/local/docker/athome/430_hassapps_jl
docker build -f _docker/Dockerfile -t 430_hassapps_jl:local .
```

Older Docker installations may display a warning that the legacy builder is deprecated. The warning is not a build failure. Install Buildx on the  system running Docker:

```text
sudo apt update
sudo apt install docker-buildx-plugin
```

Then build with Buildx and load the result into the local Docker image store:

```text
docker buildx build --load -f _docker/Dockerfile -t 430_hassapps_jl:local .
```

The `--load` option makes the image available to Portainer. Verify it before deploying the stack:

```text
docker images 430_hassapps_jl
```

If the build reports `lookup registry-1.docker.io: i/o timeout`, the NUC cannot resolve or reach Docker Hub. Check the connection before retrying:

```text
docker pull julia:1.13.3-trixie
getent hosts registry-1.docker.io
curl -I https://registry-1.docker.io/v2/
```
The legacy-builder deprecation message is only a warning; the Docker Hub timeout is the actual build failure. The build also needs outbound access to install the Julia packages during `Pkg.instantiate()`.

### Dependencies at start

The image already contains the packages from `Project.toml`/`Manifest.toml` as they were at build time. The entrypoint runs `Pkg.instantiate()` on every start; this is idempotent and installs only what is missing from `/baked` and `/depot`. There is no marker file: a marker would go stale when a library is added.
The run system needs outbound access to the Julia package registry only when a library was added.

#### Steps

1. Create `project/_config/project.toml` and `project/_config/secrets.toml` from the example files and fill them in, see [Project configuration](project-configuration.md) and [Secrets](secrets.md). Never commit `secrets.toml`.
2. Copy the files to the run system with the `Deploy Dev to NUC` task and build the image as described above.
3. Create the stack in the Portainer Web editor with the Compose file below and deploy it.
4. Follow the output in the container logs of Portainer, or with `docker logs -f 430_hassapps_jl`.
5. Stop and start the container in Portainer, or with `docker stop 430_hassapps_jl` and `docker start 430_hassapps_jl`.

The container restarts automatically (`unless-stopped`). Changes to `project.toml` or the module list need a restart: `docker restart 430_hassapps_jl`. New entries in `apps.toml` start automatically; removed entries are stopped; changes to listed app files are reloaded without a restart (see [Hot reload](@ref)).

## Run the Docker container

Create a stack in the Portainer Web editor with this Compose file.

```yaml
services:
   430_hassapps_jl:
      container_name: 430_hassapps_jl
      image: 430_hassapps_jl:local
      restart: unless-stopped
      stop_signal: SIGINT
      stop_grace_period: 30s
      environment:
         - TZ=Europe/Brussels
      networks:
        - ah_intern
        - ah_local
      ports:
         - "5051:5051"
      extra_hosts:
         - "host.docker.internal:host-gateway"
      volumes:
         - /etc/localtime:/etc/localtime:ro
         - ${FBASE}430_hassapps_jl/base:/app/base
         - ${FBASE}430_hassapps_jl/project:/app/project
         - ${FBASE}430_hassapps_jl/log:/app/log
         - ${FBASE}430_hassapps_jl/julia_depot:/depot
         - ${FBASE}430_hassapps_jl/Project.toml:/app/Project.toml
         - ${FBASE}430_hassapps_jl/Manifest.toml:/app/Manifest.toml
      healthcheck:
        test: ["CMD-SHELL", "test $$(( $$(date +%s) - $$(stat -c %Y /app/log/heartbeat) )) -lt 120"]
        interval: 60s
        timeout: 10s
        retries: 3
        start_period: 120s

networks:
  ah_intern:
    external: true
  ah_local:
    external: true
```

## Stopping the container

`stop_signal: SIGINT` makes `docker stop` send the same signal as Ctrl+C, which `HASSapp.jl` turns into a clean shutdown: the apps run `terminate!`, the engine loops end and the connections close. Julia runs as PID 1 and does not react to the default SIGTERM. `stop_grace_period: 30s` gives the shutdown time before Docker kills the container.

## Health Check

The engine supervisor touches `/app/log/heartbeat` after each successful health cycle. The healthcheck tests the age of that file, so it detects a stalled engine without requiring `curl` or a separate HTTP endpoint.

## Helper scripts

The `copy2nuc.py` deployment script uploads `base/`, `project/`, `_docker/`, `Project.toml` and `Manifest.toml` to the configured `nuc_root`. It does not upload `log/`, so create that directory on the NUC if it does not already exist. It also excludes `.cache` and `__pycache__` directories.

## Network

The container joins the external Docker networks `ah_intern` and `ah_local` (create them in Docker or Portainer first) and does not use `network_mode: host`. On `ah_local` it reaches other containers by name, for example the MQTT broker.

- Outbound connections (Home Assistant, MQTT, Modbus, HTTP APIs) work by default. Use a hostname or LAN IP, never `localhost`. When Home Assistant runs on the Docker host, use the host's LAN address or `host.docker.internal` (enabled by `extra_hosts`). When it runs in the same compose network, use its service name.
- Inbound endpoints (`http_listen` module, health check) need the port published, for example `ports: ["5051:5051"]`, and the server must listen on `0.0.0.0`, not `127.0.0.1`.
- `privileged` and `NET_ADMIN` are not needed. Add `cap_add: [NET_RAW]` only if something such as ICMP ping fails.
- Not available on bridge: multicast and broadcast discovery (mDNS, SSDP, UDP broadcast). Home Assistant sees the container's bridge IP instead of the host IP, which matters only for IP based restrictions such as `trusted_networks`.
