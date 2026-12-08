#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
./build.sh
clang++ -std=c++17 -O2 -Wall -Wextra -fsanitize=address,undefined \
  Tests/cpu.cpp Source/Octree.cpp Source/Sim.cpp -o "$test_dir/cpu"
"$test_dir/cpu"
clang++ -std=c++17 -O2 -Wall -Wextra -fobjc-arc -framework Metal -framework Foundation \
  Tests/gpu.mm Source/Renderer.mm Source/Octree.cpp Source/Sim.cpp -o "$test_dir/gpu"
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 "$test_dir/gpu"
