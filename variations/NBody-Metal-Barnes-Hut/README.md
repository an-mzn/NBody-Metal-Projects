# GPU-Accelerated Barnes-Hut

See the [independent engineering audit](AUDIT-REPORT.md) for reproduced results and corrective changes.

Variation 13 extends [Shape Choreography](../NBody-Metal-Shape-Choreography/) with selectable exact tiled, stratified and 3D Barnes-Hut forces. The octree can be built either on the CPU or entirely in Metal. All four modes run force evaluation and integration on the GPU.

## Build and run

- From the repository root, run `./run 13`.
- From this directory, run `./build.sh` for the console and viewer, or `./build.sh --viewer` for just the viewer. Xcode and its Metal toolchain are required.
- For music playback, run `Tools/setup_instruments.sh` once if the shared NBody analysis runtime is missing. Demucs fetches the six-stem model on its first run. Reuse of local tracks, prepared instrument stems and analysis caches follows Variation 12.
- Run `Tests/run.sh` for sanitizer-checked C++ tests and GPU tests with Metal API and shader validation.
- See [benchmark commands and results](BENCHMARKS.md) and [engineering evidence](ENGINEERING-EVIDENCE.md).

## Viewer

The setup dialog includes force algorithm, theta, sample budget and presets. **Original visual motion** selects the inherited 3,000-source stratified budget. **GPU tree · balanced** selects theta 0.75, and **GPU tree · tighter opening** selects theta 0.5. The setup supports 100–1,000,000 particles, with direct mode limited to 50,000. Leaf capacity and maximum tree depth are configurable in the console and through `ForceConfig`. There is no automatic mode switching.

**Controlled physics** uses unit particle gravity, disables the central potential and audio, and advances with a fixed step when running. **Diagnostics** shows completed-step latency and drawable presentation FPS. Tree build and traversal timings are sampled every 30 submitted steps to limit instrumentation overhead. **Tree bounds** overlays the root and occupied first-level octants with the same camera and depth buffer as the particles. The overlays are off by default.

| Starting shape | Initial flow |
| --- | --- |
| Double Torus | Two interlocked rings with opposing circulation |
| Trefoil Knot | Flow along a woven tube |
| Spiral Vortex | Four rising spiral arms |
| Folded Ribbon | Lengthwise flow through a broad half-twist |
| Two Clusters | Two spinning clouds in a shared orbit |
| Sphere | Variation 9’s filled sphere with solid-body rotation |

Space pauses or resumes, **R** restores the deterministic initial state, and **S** returns to setup to change mode or shape. Drag to rotate, right-drag to pan, scroll to zoom, double-click or press **C** to reset, and press **1** for the camera tour. **Control-Command-F** toggles full screen. **Command-O** opens audio and **Option-R** controls recording. The viewer starts paused.

Variation 12 contributes the initial positions, velocities and masses, the Kelvin point colour palette, the camera, the audio analysis and recording path, and the symplectic Euler integration rule. In the audio view, playback time drives the timestep and modulation. Bass and overall energy scale gravity. The lead-stem envelope modulates the two softened central potentials. The position shader draws the integrated particle positions directly.

## Force calculation

For target i, each source j contributes `G mⱼ (pⱼ − pᵢ) / (|pⱼ − pᵢ|² + 0.1)^(3/2)`. Base G is 0.0001. The softening term bounds near-contact accelerations and preserves the Variation 12 force law. Integration adds the central contribution and applies the external gravity multiplier, then updates velocity and position using the new velocity. The force buffer therefore exposes unmodulated particle-to-particle acceleration for like-for-like comparisons.

- **Direct** visits all sources in a threadgroup tile. The self displacement evaluates to zero. Each group is padded to a full tile, and its inactive lanes reach both barriers. Work is O(N²).
- **Stratified** takes one deterministic hashed index from each of S contiguous index strata and scales the result by N/S, as in Variation 12. Work is O(N·min(N,S)) and becomes linear in N at a fixed budget. Unequal stratum sizes can create a small weighting bias, and correlated initial index structure can dominate force error.
- **Barnes-Hut** recursively divides a cubic bounding volume into eight octants, allocating only occupied children. A node records total mass and its mass-weighted centre. An internal node can replace its descendants with a single source if its full cube width divided by distance to its centre of mass is below theta and the target's permutation index lies outside the node range. The comparison is squared and uses unsoftened distance. The force from an accepted node uses the original softening. Opened leaves evaluate individual sources and exclude the target explicitly. Theta zero gives direct interactions in spatial order, with differences from floating-point summation.

For well-distributed data, tree construction and traversal typically scale as O(N log N). Close clustering, a tight theta, a small depth limit, or a nearly exhausted allocation can increase direct work substantially. Depth, capacity and exact-leaf handling make degenerate distributions terminate without omitting sources. The CPU reference accumulates mass and moment in double precision. Metal uses FP32 SIMD reductions.

## Data flow and resource ownership

```text
audio clock / UI → timestep and external gravity scalars
positions + masses → optional octree build → source packing → particle force buffer
particle force buffer + central potential → velocity and position integration
integrated positions → MetalKit points and camera
```

**Hybrid build.** The CPU octree partitions an index permutation into contiguous child ranges, accumulates weighted moments, and writes a flat node array. Hybrid only reads unified-memory positions after the previous integration command has completed. It skips an asynchronous update while the simulation still owns the buffer for writing. Shared upload buffers are reused and grown if required. Queue order allows rendering to read positions and bounds without a GPU-to-CPU copy.

**GPU build.** Bounds are reduced by tiles and then to one root. Large roots (32,768 and above with positive depth) use a parallel eight-bin histogram, tile prefixes and scatter. Remaining levels use one threadgroup per occupied node. Each group reduces weighted position and mass, counts octants, and reserves a contiguous block of children with an atomic compare-and-exchange. The group partitions its disjoint index range through scratch storage. Frontier counts feed indirect Metal dispatches for the next level. Mass aggregation is fused into this top-down partition, so a separate bottom-up pass and a global Morton sort were unnecessary for this design. Consecutive octants have the same ordering principle as successive Morton digits. Intermediate buffers are persistent, and no CPU data transfer or wait is required between steps in the normal GPU mode.

**Traversal layout.** Each 48-byte node has two 16-byte vectors for cube and mass data and four 32-bit indices for range and links. Opened nodes descend through the first child. Finished or accepted nodes jump to an escape link. A last child inherits the parent escape, so traversal needs no per-thread stack. Target threads follow the spatial permutation. A pack pass puts all leaf sources in contiguous float4 storage. Acceleration is scattered back to particle IDs so rendering and velocity buffers keep their established layout.

**Synchronisation.** In a build level, device-memory barriers protect intra-group scatter and copy, and encoder boundaries order dependent levels and indirect arguments. Metal's tracked buffer hazards and one command queue order tree, force, integration and rendering work. Two in-flight asynchronous simulation steps are allowed, except hybrid additionally gates on the prior position writer. Synchronous profiling can split build, force and integration into separate command buffers to get completed GPU times. The main benchmark also measures the ordinary combined-command path.

**Bounds and failure handling.** CPU reference tests can filter invalid particles to validate recovery. Application uploads reject non-finite or out-of-range state, and the integrator retains each affected particle's last viable state if an update would push its position or velocity beyond the supported bound. The completion handler reads a per-command status flag and the viewer pauses and reports the rejection. The status flag has no particle or tree data. Positions and velocities are limited to magnitude 10¹² per component and input masses from the smallest normal FP32 value to 10¹². Native allocation uses a leaf-size-derived cap bounded by 2N nodes. Capacity failure converts the affected internal candidate into an exact leaf. Max depth is 24, and a coincident root remains a single leaf. There are no per-step GPU buffer allocations.

## Limits

The model uses softened point masses, artist-driven forces and a simple integrator. It does not enforce pairwise momentum symmetry in approximate modes. The physics test isolates a two-body orbit, and that result does not establish energy behaviour for complex evolving systems. The octree overlay shows two levels. Available hardware counters and instrumentation in this work support completed GPU times, but no occupancy, bandwidth or cache-hit figures were collected. See [BENCHMARKS.md](BENCHMARKS.md) for measured constraints and next optimisation targets.
