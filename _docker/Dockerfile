FROM julia:1.13.3-trixie
ENV JULIA_DEPOT_PATH=/depot:/baked

WORKDIR /app

COPY Project.toml Manifest.toml ./

RUN JULIA_DEPOT_PATH=/baked julia --project=/app -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'

COPY _docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
