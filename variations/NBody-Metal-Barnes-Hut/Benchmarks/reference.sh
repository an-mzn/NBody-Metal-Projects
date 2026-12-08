#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
legacy="../NBody-Metal-Shape-Choreography"
output="${1:-Benchmarks/audit-reference.csv}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun -sdk macosx metal -c "$legacy/Shaders/nbody.metal" -o "$tmp/legacy.air"
xcrun -sdk macosx metallib "$tmp/legacy.air" -o "$tmp/audit-v12.metallib"
clang++ -std=c++17 -O3 -fobjc-arc -framework Metal -framework Foundation \
  Benchmarks/reference.mm Source/Octree.cpp "$legacy/Source/Sim.cpp" -o "$tmp/reference"
{
  echo 'mode,n,repeats,mean_ms,median_ms,p95_ms,steps_per_s,cpu_tree_ms,cpu_force_ms,cpu_integration_ms,abs_rms,abs_median,abs_p95,abs_max,rel_rms,rel_median,rel_p95,rel_max,legacy_modulated_position_max_error'
  for n in 1000 5000 10000 25000 50000 100000 250000 500000 1000000; do
    (cd "$tmp" && ./reference v12 "$n" 24)
    if [[ "$n" -le 50000 ]]; then (cd "$tmp" && ./reference cpu "$n" 12); fi
  done
} > "$output"
