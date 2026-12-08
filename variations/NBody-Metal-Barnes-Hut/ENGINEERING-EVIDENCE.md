# Engineering evidence

The [independent engineering audit](AUDIT-REPORT.md) records a separate reproduction of the results, compares with the actual Variation 12 viewer and renderer, and provides current CV wording. Numbers in this file are the original implementation measurements.

Variation 13 builds on the existing Shape Choreography project. The implementation, tests and benchmark harness in this variation were produced with Codex assistance. The attribution below distinguishes project history and measured outcomes. Personal contribution should be described only to the extent it can be substantiated in an interview.

## Implemented and runtime-verified

| Capability | Evidence |
| --- | --- |
| Softened exact tiled, configurable stratified, hybrid Barnes-Hut and native Barnes-Hut GPU force evaluation | `Shaders/nbody.metal` (`nbody_forces_tiled`, `tree_forces`), `Source/Renderer.mm` (`Renderer::step`), `Tests/gpu.mm` |
| 3D octree with direct leaves, weighted centres, exact target containment and escape links | `Source/Octree.cpp` (`Octree::split`, `Octree::force`), `Tests/cpu.cpp`, GPU tree invariant tests |
| GPU-resident construction, traversal and integration | `Renderer::encodeTree`, `tree_bounds`, `root_histogram`, `root_prefix`, `root_scatter`, `tree_split`, `tree_advance` |
| Completed compute steps through one million particles in stratified and both tree modes | [Raw timings and accuracy](Benchmarks/compute.csv). The direct sweep stops at 50,000. |
| Speed advantage over direct for the tested large counts | At 50,000, median GPU Barnes-Hut step was 1.50 ms versus 13.85 ms direct (about 9.3×), with 3.43% initial force p95 relative error. Crossover was between tested points of 5,000 and 7,500 on Double Torus. |
| Speed at similar measured approximation error | At 250,000, 7.77 ms and 3.23% p95 with native theta 0.75, versus 60.00 ms and 3.17% p95 with 48,000 stratified samples. The fixed 3,000-sample baseline was still faster, with 17.70% p95 error at that count. |
| Locality and root-parallelisation experiments | Source packing reduced GPU force phase from 4.13 to 2.71 ms at 100,000. Tiling the root reduced GPU build time from 1.76 to 0.73 ms in an isolated trial. Native payload sizing reduced allocated buffer lengths from about 17.21 to 9.16 MB at the same count. [Benchmark evidence](BENCHMARKS.md) |
| Music-driven viewer compatibility | [Presented-frame and audio-step results](Benchmarks/viewer.csv) across the four modes and all five original initialisations. Physics, point colours, orbit camera and playback remain in their original component boundaries. |

Inherited from Variation 12 are the five initialisation shapes, deterministic velocities and masses, particle colours, audio analysis and lead envelope, central potential, the underlying integration rule, and the camera and recording architecture. The original sampled selection is carried forward, with a configurable source cap and a revised shared tiled path.

The performance experiments were runtime-verified on one Apple M5 Pro. Generalisation to other GPUs and particle distributions requires separate measurements. GPU performance counters and speaker-to-screen timing were unmeasured. Multipole expansions, a global Morton radix-sort builder, bottom-up aggregation and live algorithm switching remain proposed. The two-level wire overlay is a debug tool and does not represent deeper subdivisions.

## Evidence-backed CV wording

Use a bullet only with accurate attribution to your contribution.

- Developed and benchmarked a Metal 3D N-body simulator variant with GPU-resident octree construction, stackless Barnes-Hut traversal and one million tested particles.
- Measured a 9.3× reduction in median simulation-step latency versus tiled all-pairs at 50,000 particles on Apple M5 Pro, with 3.43% p95 relative acceleration error on the tested initial distribution.
- Validated four Metal force modes against double-precision direct references using deterministic inputs, degenerate-tree tests and separate compute and presented-frame benchmarks.

## Interview questions and answer notes

**Why use a 3D octree and a monopole at each accepted node?**

The state is three-dimensional. A cube halves on each axis, producing up to eight occupied children. All entries in a subtree collapse into a centre of mass `Σ mᵢpᵢ / Σ mᵢ` with mass `Σ mᵢ`. Its monopole approximates distant source forces. The first-order term about that centre cancels by construction. Opening nodes at a lower theta trades more traversal for lower spatial approximation error. Detail is retained in near nodes and exact leaves.

**How do you exclude self-interaction even when cubes touch?**

Membership follows the permutation, not a floating-point cube containment test. Each node's descendants occupy a contiguous half-open range. If a target index is in that range, traversal opens the node. Within a leaf, the target's permutation slot is skipped. Coincident distinct particles remain valid sources, with zero displacement and finite softening. The strict opening inequality ensures theta zero opens internal nodes.

**Where is the GPU parallelism, and what limits it?**

Bounds use tile reduction. Upper-level partitioning can be throughput-limited because there are few nodes and each holds many particles. The large-root optimisation splits that work into per-tile histograms, computes disjoint prefix offsets and scatters in parallel. At deeper levels, there are many independent nodes. SIMD reductions accumulate each group's mass and moment, while atomic reservations produce disjoint child ranges. Directional differences in traversal can still cause lane divergence. Spatial target order and contiguous packed leaves address locality, with the benchmark recording their combined effect rather than claiming a measured occupancy percentage.

**Why use escape links instead of a stack?**

Sibling roots are contiguous. An accepted node jumps to its next sibling, or to an ancestor's next sibling by using the escape it inherited. An opened node descends to its first child. This effectively encodes a depth-first walk even when the GPU allocates nodes breadth-first. It avoids an overflow-prone private stack and trades an index per node for simpler thread state. Depth and allocation guards still bound construction.

**How are positions synchronised across render and compute?**

Build, force, integration and render are encoded or submitted in dependency order on one queue. Resource hazards and explicit buffer barriers cover dependent kernels inside compute encoders. The GPU builder needs no host position access. The CPU hybrid path waits for or skips past unfinished position writers before reading shared memory. Buffer lifetimes extend through commands that reference them. Renderer restart stages a queued upload after earlier use.

**Why retain sampling and direct modes if Barnes-Hut scales better than direct?**

Direct is the numerical reference and can win for small N. Sampling is roughly O(NS) with a fixed source cap and is a fast artistic baseline. It becomes expensive when the sample budget must increase to meet a low error target. Barnes-Hut typically has O(N log N) work and apportions effort according to spatial structure, with distribution-dependent cost. At 250,000 particles the GPU tree and 48,000 samples were within 0.06 percentage points of relative p95 error and gave 7.77 vs 60.00 ms medians. At the 3,000-sample budget, sampling gave 3.85 ms and 17.70%. Which mode wins depends on the accuracy target.

**What did the benchmark actually establish?**

Use identical frozen initial states for the accuracy checks and reset both timed runs to the same seed. The main timing uses completion wall time and captures total simulation-step cost. GPU phase measurements use separate command buffers and therefore have their own timing column. The viewer tracks presented drawable timestamps, distinct from completed physics updates. Sampling target forces against all sources bounds the cost of high-count reference work without changing those reference accelerations. The results establish this machine and these inputs. An exact GPU crossover between measured counts is untested.

**What happens when a tree runs out of nodes or the configuration is invalid?**

A native builder reserves children with a bounded atomic operation. A failed reservation leaves the parent as an exact leaf. A highly concentrated or coincident system can be expensive, but partitioning terminates and forces are still covered. Application uploads reject non-finite and out-of-range particles. Controlled tests verify weighted moments, permutation completeness, leaf coverage, bounds, escapes, evolution and exact-force recovery. Numerical equivalence at theta zero is tolerance-based because accumulation order differs.

**What would you profile next?**

At one million particles and theta 0.75, native traversal and packing used 22.10 ms and construction used 13.70 ms. Compare an upper-level multi-digit partition or a radix-sorted linear tree under the same conditions. Test alternative leaf sizes and a per-target group traversal on the clustered shapes, and sample Metal counters on the actual hardware to distinguish divergence and memory bandwidth. Use the reference suite to check whether a change affects the approximation.
