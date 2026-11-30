#!/bin/sh
set -e

julia --project=/app -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'

exec julia -t auto,1 --project=/app /app/base/HASSapp.jl
