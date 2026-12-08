# Variation 13 independent engineering audit

Audit date 8 December 2026. Machine Apple M5 Pro 20-core GPU, 64 GiB, macOS 27.2.1 (26B8132), Xcode 27.2 (27B52), Metal 32023.922. Starting HEAD `dff1b8f` and initial uncommitted inventory are recorded in [audit-initial-state.txt](Benchmarks/audit-initial-state.txt). Variation 12 and all earlier variations retain their original source files.

## Requirement verification matrix

| Requirement | At start | Verification and evidence | Defect or correction | Final |
|---|---|---|---|---|
| Independent variation and V12 foundation | Implemented | Source inventory, byte comparison of initializer and music analysis, viewer and shader diffs | None | PASS |
| Existing variations unaffected | Implemented | Git diff against initial HEAD, original V12 built in a temporary directory | Audit instrumentation confined to the temporary copy | PASS |
| Clean build and launch | Implemented | Test script builds both V13 binaries and root launcher exercised | None | PASS |
| V12 points, camera, shapes, setup and input | Implemented | Identical point math, camera and initializer source comparison, launcher and viewer checks | Stale bounds hidden on audio replacement | PASS |
| Audio, recording, modulation and central potential | Implemented | Audio playback bench, independent modulated step test, inherited recording code | Failed replacement preserves the running configuration, restart leaves pending analysis valid | PARTIAL |
| Exact all-pairs and tail barriers | Implemented | Shader inspection and double-precision force comparisons, including partial threadgroups | None | PASS |
| V12 stratified selection and mass compensation | Implemented | Original renderer and shader measurements, independent sampling reconstruction, matching p95 against V12 | Removed repeated hash and strata division from tiled loads | PASS |
| CPU reference, hybrid tree and native Metal tree | Implemented | CPU/GPU invariants and numerical comparisons, command and shader inspection | Narrowed shader publication to the fields being changed | PASS |
| Tree rebuilding, bounds, mass, containment, exact leaves and degeneracy | Implemented | Regression cases across depth, duplicates, unequal masses, extreme cluster and parallel root threshold | Reject subnormal masses at input | PASS |
| Buffer bounds, capacity and execution order | Implemented | Layout assertion, explicit stage ordering audit, validation-enabled GPU execution | Removed unnecessary whole-node rewrite | PASS |
| Numerical and multi-step tests | Implemented | Sanitizer and Metal suites, 200-step orbit and analytical modulated step | Added analytical path independent of the tree and direct references | PASS |
| Matched V12, CPU, hybrid, native and direct performance | Missing matched V12/CPU | Completed timing runs and accuracy CSVs | Added original renderer and CPU benchmark harness | PASS |
| Phase timing and device counters | Partial | Timed tree, force and integration, CPU reference phases | Native partition and moment reduction are fused; no individual timings or device utilisation claims | PARTIAL |
| Time/accuracy frontier and baseline selection | Partial | Per-count empirical Pareto analysis using matched target set | Added reproducible frontier | PASS |
| Viewer presentation versus completed simulation | Implemented | Audible-track viewer runs and separate completion/presentation counters | Added original V12 viewer probe | PASS |
| Evidence and documented limits | Partial | Original claims recategorised against independently collected data | Audit and amended engineering evidence | PASS |

Recording file export remains independently unverified. Performance evidence applies to the stated hardware, tested shapes and configurations. Metal GPU timestamps measure the isolated phase-command experiment, while median and p95 end-to-end use phase commands combined in their normal scheduling path. Neither measures occupancy or bandwidth.

## Architecture and safety

- **CPU:** accepts configuration and initial data, builds the hybrid tree, encodes all commands, and runs the double-precision reference calculations. A hybrid tree is rebuilt only after its previous position-writing command has finished.
- **Metal native:** `tree_bounds` and `tree_root` establish the domain. Large roots use the `root_histogram` / `root_prefix` / `root_scatter` path. `tree_split` partitions occupied octants and reduces their weighted source moments, followed by `tree_advance` updating indirect dispatch arguments. There are no Morton keys or global sort. Later levels partition disjoint ranges of the permutation with group-local atomics and scratch. The CPU encodes these passes from static configuration and does not read back the tree or particles during a native step.
- **Force and integration:** `nbody_forces_tiled` tiles all sources when direct, or gathers a fixed hash-stratified sample using current positions and the established N/S compensation. Both tree modes pack spatially ordered sources, then `tree_forces` performs stackless traversal; a target inside a node's permutation range cannot accept that node as a monopole. The 48-byte nodes use paired float4 blocks and four indices, with depth and allocation bounds. Failed capacity reservations leave all the affected sources in exact leaves. `integrate` applies the external central field and gravity scale and writes velocity before advancing position. Point and optional box render passes share the ordered queue.
- **Synchronisation:** full direct threadgroups participate in both tile barriers, including padded lanes. Native tree levels use command-encoder boundaries, explicit compute barriers and a group device barrier for scatter/copy. Metal's retained, tracked resources keep replaced hybrid buffers alive as long as submitted render work needs them. The viewer counts completed physics callbacks and actual presented drawables independently. Asynchronous backpressure returns a skipped step to the caller and does not increment completions.

For a fixed sample budget S, tiled sampling remains O(N·min(N,S)). A native or hybrid step benefits from typical distribution-dependent tree traversal. Dense leaves and conservative opening can approach quadratic work. Fully coincident roots have a separate zero-force path. The 1,000,000 cap is a supported input limit and a benchmark observation. It does not imply real-time rendering for every mode or a monopolisation-free worst-case timestep.

## Corrective changes and tests

- `App/AppDelegate.mm` validates an audio replacement before mutating playback, pauses on successful replacement, hides the old tree immediately, and leaves active analysis running when Restart is pressed during preparation.
- `Source/Octree.cpp` rejects subnormal masses so that a positive CPU value cannot become zero during a Metal reduction. `Shaders/nbody.metal` updates the node child and moment fields without rewriting the live cube/range.
- `Source/Renderer.mm` precomputes the legacy deterministic sampled IDs once per configuration. At 100,000 particles with 3,000 sources the raw before/after force phase was 1.567/1.338 ms. Completed-step medians were 1.721/1.531 ms and p95 relative errors matched at 13.71%. Different runs exhibit host timing variance, so this comparison is confined to the tested machine and case.
- `Tests/run.sh` passed twice for the baseline and final audit. The suite covers empty and single CPU inputs, paired particles, uneven masses, five shapes, clusters, coincident and large coincident roots, boundary movement, depth and constrained node capacity, arbitrary tails, invalid input, and conservation on a controlled 200-step orbit. The audit adds an independent analytical update with non-unit gravity and central attraction for every force mode, plus a subnormal-mass rejection test. The Metal validation runtime emitted an unchanged CoreAnalytics diagnostic while all assertions passed.

## Benchmark results

Reproduce from the Variation 13 directory:

```bash
Tests/run.sh
python3 Benchmarks/run.py Benchmarks/audit-compute.csv --repeats 24
Benchmarks/reference.sh
python3 Benchmarks/pareto.py > Benchmarks/audit-pareto.csv
python3 Benchmarks/viewer_v12.py /tmp/nbody13-audio.wav Benchmarks/audit-viewer-v12.csv
python3 Benchmarks/viewer.py /tmp/nbody13-audio.wav Benchmarks/audit-viewer-v13.csv
```

The audio excerpt is stereo PCM, 44.1 kHz, made from the 15–30 second interval of the local `Spill your time.mp3` track using the command in [BENCHMARKS.md](BENCHMARKS.md). The benchmark uses the same representative track, shape, camera and default dynamics in both viewers. It times a six-second window after a two-second warm-up. The V12 probe adds only presentation/completion counters, prescribed inputs and timing output to a temporary copy. Each reported rate uses actual completed work.

Compute cases use Double Torus, seed 42, six warm-up steps, a 0.008-second timestep, unit force scaling and zero external field. CPU mode uses 12 steps per case and the GPU modes use 24. Percentiles use nearest rank. The double-precision direct reference covers all sources and the same reproducibly chosen 128 targets in every mode. Relative error suppresses tiny denominators using 0.1% of the selected targets' RMS reference acceleration, with an absolute floor of 10⁻¹². Raw files contain absolute and relative RMS, median, p95 and maximum. Original V12 acceleration is reconstructed from a one-step position read, with roughly 10⁻⁷ absolute precision in this scene. This is sufficient for sampling error but should not be used to rank same-source exact arithmetic by rounding noise.

### End-to-end compute medians, ms

| Particles | Original V12 | V13 stratified | V13 exact | CPU tree | Hybrid | Native |
|---:|---:|---:|---:|---:|---:|---:|
| 1,000 | 0.272 | 0.214 | 0.203 | 0.540 | 0.365 | 0.351 |
| 5,000 | 0.702 | 0.312 | 0.458 | 3.771 | 0.746 | 0.745 |
| 10,000 | 0.501 | 0.381 | 0.940 | 9.016 | 0.517 | 0.651 |
| 25,000 | 0.888 | 0.513 | 3.252 | 31.317 | 1.156 | 1.166 |
| 50,000 | 1.130 | 0.900 | 11.574 | 86.142 | 2.123 | 1.551 |
| 100,000 | 2.029 | 1.531 | — | — | 5.334 | 3.575 |
| 250,000 | 4.666 | 3.472 | — | — | 11.955 | 7.721 |
| 500,000 | 9.159 | 6.757 | — | — | 25.883 | 17.279 |
| 1,000,000 | 18.266 | 13.143 | — | — | 54.597 | 35.368 |

Original V12 and V13 stratified use up to 3,000 sources. Trees use θ 0.75, 24-particle leaves and depth 16. The matched CPU and direct sweeps stop at 50,000. The full compute sweep recorded 149 rows without timeouts. GPU-tree p95 wall times were 3.777 ms at 100,000, 8.639 ms at 250,000 and 39.562 ms at one million. Modeled buffer lengths in the raw results are allocation estimates and exclude runtime residency, driver and window overhead.

### Selected latency / error points

| Particles | Mode | Completed median, ms | Relative force error p95 |
|---:|---|---:|---:|
| 50,000 | Exact | 11.574 | 0.00060% |
| 50,000 | Original V12, 3,000 sources | 1.130 | 13.75% |
| 50,000 | GPU tree, θ 0.75 | 1.551 | 3.43% |
| 100,000 | Stratified, 6,000 sources | 2.902 | 7.99% |
| 100,000 | GPU tree, θ 1.0 | 2.505 | 8.13% |
| 100,000 | GPU tree, θ 0.75 | 3.575 | 3.14% |
| 100,000 | GPU tree, θ 0.5 | 6.080 | 1.40% |
| 250,000 | Stratified, 3,000 sources | 3.472 | 17.70% |
| 250,000 | Stratified, 48,000 sources | 51.115 | 3.17% |
| 250,000 | GPU tree, θ 0.75 | 7.721 | 3.23% |
| 250,000 | GPU tree, θ 0.5 | 14.332 | 1.46% |

See [audit-compute.csv](Benchmarks/audit-compute.csv), [audit-reference.csv](Benchmarks/audit-reference.csv), and the [empirical Pareto frontier](Benchmarks/audit-pareto.csv). Frontier values are compared at 0.001 ms and 0.01 percentage point precision so insignificant force rounding does not create a separate result. The frontier is limited to tested inputs and parameter values.

## Engineering assessment

- **Direct** is the exact GPU path and wins against the tree at tested small counts through 5,000. Both tree modes first beat it at the next measured point, 7,500. Native was 7.46× faster than direct at 50,000 with 3.43% p95 error.
- **Stratified** is still the latency leader at the original budget on large systems and preserves V12's sampling behavior. V13 measured a lower median than V12 at that budget. Retain **3,000-source stratified** as the launch default.
- **Hybrid** can be competitive at modest counts and remains the alternative if the native builder is unavailable. At 100,000, CPU construction and upload consumed roughly 2 ms. Native builds locally and can keep two steps in flight without waiting for the CPU to obtain particle positions for the next build.
- **Native** is the better approximate path for the tested higher-count accuracy targets. At 250,000, θ 0.75 was 6.62× faster than the 48,000-source sample at a 0.06 percentage-point p95 error difference. Keeping the original 3,000-source budget still ran faster but incurred 17.70% error there. Native was faster than hybrid above 25,000 in the tested main sweep. At one million particles the GPU build averaged 13.83 ms and force/packing averaged 21.61 ms. Tree force remains the largest phase. Tighter θ and clustered distributions can make high counts impractical for interactive use.
- **Recommended alternate preset:** native θ 0.75, leaf 24. Use θ 0.5 when force accuracy matters more than speed. The software accepts larger budgets and conservative θ values, but low θ or all-source-equivalent budgets at very high N can exceed interactive constraints.

## CV evidence

Use these only with accurate personal attribution. The original variant and audit corrections include Codex-assisted implementation.

- Verified a 3D Metal Barnes-Hut pipeline through one million particles, including native bounds reduction, octant partitioning, moment aggregation and stackless traversal.
- Reproduced a **7.46× median step speedup** over exact tiled forces at 50,000 particles on M5 Pro, with **3.43% p95 relative force error**.
- At 250,000 particles, measured **7.72 ms versus 51.12 ms** for GPU Barnes-Hut and 48,000-source stratification at **3.23% versus 3.17% p95 relative force error**, respectively.

### Audio-reactive viewer

1920 × 1200 drawable, Double Torus, same audio excerpt, approximately 60 Hz presentation target. Other shape and algorithm combinations appear in [the V13 viewer run](Benchmarks/audit-viewer-v13.csv). [The instrumented V12 viewer run](Benchmarks/audit-viewer-v12.csv) uses unchanged force, integration and render paths.

| Particles | Mode | Presented FPS | Completed steps/s |
|---:|---|---:|---:|
| 30,000 | V12 sampled | 60.0 | 60.0 |
| 100,000 | V12 sampled | 60.0 | 60.0 |
| 100,000 | V13 sampled | 60.0 | 60.0 |
| 100,000 | V13 native θ 0.75 | 59.9 | 59.8 |
| 500,000 | V12 sampled | 60.0 | 60.0 |
| 500,000 | V13 sampled | 60.0 | 60.0 |
| 500,000 | V13 native θ 0.75 | 46.8 | 33.0 |
| 1,000,000 | V13 native θ 0.75 | 24.5 | 16.2 |

At 100,000 the native path delivers a better force approximation at near refresh-cap presentation. The V12 viewer is already near the display limit, so these runs establish no general presentation-rate improvement. At 500,000 the native tree trades presentation smoothness and completed steps for better accuracy. Clipped audio-clock deltas limit how much time the simulation advances after missed updates. High-count benchmark rates should therefore be kept separate from claims of equivalent simulated time or real-time visual playback.

### Numerical failure visibility

The original step guard retained the previous finite position and velocity but allowed the application to treat a rejected update as a successful completion. The final build exposes an integration status flag per in-flight command slot. Successful steps still use the normal path. A failed synchronous integration throws and a failed asynchronous one is excluded from the completed count, logs once and pauses the viewer with a restart prompt. This adds a host read of a few status bytes after the command completes, with no particle or tree readback. The regression deliberately drives an extreme, initially valid particle outside the model and checks rejection, retained finite state and reset. A separate [final-build compute check](Benchmarks/audit-final-check.csv) repeats the short sweep after this guard was introduced.

### Remaining verification limits

- Native stage measurements group partition, sorting and moment aggregation because they share dispatches. Captured device occupancy, wave divergence and physical memory bandwidth remain unverified.
- Recording implementation is inherited and its export is unverified in this audit. No screen-recording permission was changed. Camera and point-rendering source equivalence and representative interactive controls were checked; this is not a pixel-level comparison over every audio and camera combination.
- A rejected step reports that at least one particle could not be advanced. Other particles in that dispatch may have advanced, so restart is the recovery path. The trees preserve source coverage when allocation fills, but concentrated inputs can still degrade to expensive direct leaves.

### Final launcher retest

The rebuilt `./run 13` accepted 24,577 particles and 1,800 stratified sources, and both values appeared in live diagnostics. Switching through setup to GPU Barnes–Hut propagated θ 0.62. Playback advanced physics, the camera tour and reset worked, the wire bounds appeared after a step, and Restart restored the paused initial shape with bounds hidden. The file-picker test could not finish because the native automation host returned a ScreenCaptureKit capture error on the modal panel. Playback itself ran in both audited viewers, and Cancel recovered the modal window without changing the running track. Replacement via the file picker therefore remains **UNVERIFIED** at runtime.

The 23-case final guard-build compute check again showed the 50,000-particle native tree faster than direct (1.474 vs 11.879 ms), and 100,000-particle native faster than hybrid (3.598 vs 5.251 ms), with corresponding native p95 force errors of 3.43% and 3.14%. The final GPU validation suite passed, including the deliberately rejected integration and restart-state check.
