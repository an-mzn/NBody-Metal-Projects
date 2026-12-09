# Benchmark results

Measured 8 December 2026 on a MacBook Pro with Apple M5 Pro, 20 GPU cores and 64 GiB unified memory. The records include [hardware and toolchain](Benchmarks/environment.txt), [149 compute configurations](Benchmarks/compute.csv), [viewer results](Benchmarks/viewer.csv) and raw optimisation trials. A [final-build check](Benchmarks/final-check.csv) repeated the four modes through 100,000 particles after the coincident-root fast path and final viewer fixes.

## Reproduce

```bash
./build.sh
python3 Benchmarks/run.py Benchmarks/compute.csv --repeats 24
./NBody 100000 native 0.75 24 16 3000 0 24 42
```

The console arguments are count, mode, theta, leaf capacity, depth limit, sample budget, shape ID, repetitions and seed. Modes are `direct`, `sampled`, `hybrid` and `native`. Shape IDs 0–5 follow the viewer order. ID 5 is Sphere, added after the recorded sweeps. The runner uses a timeout per configuration. It skips direct above 50,000 because of quadratic work. At larger counts, accuracy comes from double-precision CPU direct evaluation of up to 128 reproducibly selected targets against **every** source. Each mode uses the same targets at a given count and seed. The CSV holds absolute and relative RMS, median, p95 and maximum errors. Relative errors divide by the larger of the reference magnitude and 0.1% of the sampled reference RMS, with a minimum denominator of 10⁻¹².

Accuracy uses the exact initial snapshot, seed 42, G = 10⁻⁴ and softening 0.1. The timed compute runs disable rendering, audio and external forces. Six warm-up steps precede 24 timed steps at dt = 0.008 with an evolving state. A second run resets to the same seed and separately times build, force and integration using completed Metal command buffer timestamps. CPU tree time includes flattening and copying to the shared Metal buffers. Force phase time includes source packing for Barnes-Hut. GPU tree time includes bounds, partition, frontier progression and fused moments. The fused operations have a shared GPU timing column. CPU encode time is a separate host measurement. The gap between phase totals and completed wall time includes submission, scheduling, completion and instrumentation costs. It cannot be attributed to a single wait. Steps per second is the reciprocal of mean completed wall time. Buffer bytes count resident Metal payload lengths plus hybrid C++ tree working capacity, without driver, initial-upload staging or rendering allocations.

To repeat the visible viewer test, prepare a 15-second, 44.1 kHz stereo PCM excerpt of the local configured track beginning at 15 seconds, then pass its absolute path to the runner. The test uses the regular audio analysis and playback path. It warms up two seconds after playback starts, then records six seconds of presented drawable timestamps, completed simulation steps, render GPU time and the actual music gravity range. Rendered FPS uses presentation timestamps. The comparison runs Variation 13's inherited sampled mode alongside the new modes. See [viewer.py](Benchmarks/viewer.py) for the configuration list.

```bash
ffmpeg -ss 15 -i '../../tracks/Spill your time.mp3' -t 15 -ac 2 -ar 44100 -c:a pcm_s16le /tmp/nbody-audio.wav
python3 Benchmarks/viewer.py /tmp/nbody-audio.wav Benchmarks/viewer.csv
```

## Completed compute latency

Double Torus, theta 0.75, leaf capacity 24, max depth 16 and sample budget 3,000. Values are median milliseconds per step, with p95 in parentheses.

| Particles | Direct | Stratified | Hybrid tree | GPU tree |
| ---: | ---: | ---: | ---: | ---: |
| 2,000 | 0.26 (0.28) | — | 0.30 (0.32) | 0.36 (0.44) |
| 5,000 | 0.48 (1.71) | 0.51 (0.63) | 0.58 (0.62) | 0.66 (0.72) |
| 7,500 | 0.68 (0.72) | — | 0.47 (0.50) | 0.51 (0.59) |
| 10,000 | 1.03 (1.42) | 0.39 (0.43) | 0.51 (0.53) | 0.55 (0.66) |
| 25,000 | 3.56 (3.61) | 0.55 (0.59) | 1.15 (1.21) | 1.18 (2.02) |
| 50,000 | 13.85 (14.94) | 0.94 (0.97) | 2.34 (2.78) | 1.50 (1.58) |
| 100,000 | — | 1.75 (1.79) | 5.33 (5.65) | 3.55 (3.78) |
| 250,000 | — | 3.85 (4.73) | 12.29 (13.04) | 7.77 (8.60) |
| 500,000 | — | 7.52 (8.54) | 29.71 (36.11) | 17.70 (20.84) |
| 1,000,000 | — | 15.07 (15.61) | 56.19 (64.54) | 36.72 (41.09) |

The median crossover from direct to both tree modes falls between the tested 5,000 and 7,500 points. The 1,000-particle rows have startup and scheduling variability, including two configurations that dispatch the same exact kernel. Hybrid and GPU-tree timing is close at 25,000 and native is faster from 50,000 through one million in this sweep. At 100,000 particles, native completes steps about 1.5× as fast as hybrid. Results are workload and hardware dependent.

## Force accuracy and cost

25,000-particle initial snapshots, with median compute latency and relative acceleration p95.

| Shape | Stratified 3,000 | GPU θ 0.25 | GPU θ 0.5 | GPU θ 0.75 | GPU θ 1.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Double Torus | 0.55 ms / 11.90% | 2.29 ms / 0.23% | 1.38 ms / 1.47% | 1.18 ms / 3.19% | 0.94 ms / 8.47% |
| Trefoil Knot | 0.55 ms / 12.50% | 2.79 ms / 0.17% | 1.42 ms / 1.15% | 1.09 ms / 2.70% | 0.94 ms / 8.66% |
| Spiral Vortex | 0.57 ms / 9.73% | 2.80 ms / 0.36% | 1.31 ms / 1.23% | 0.97 ms / 3.58% | 0.90 ms / 7.76% |
| Folded Ribbon | 0.56 ms / 28.87% | 2.80 ms / 0.81% | 1.42 ms / 3.41% | 1.10 ms / 5.58% | 0.93 ms / 23.32% |
| Two Clusters | 0.55 ms / 7.11% | 7.18 ms / 0.25% | 2.82 ms / 2.58% | 1.60 ms / 5.50% | 1.16 ms / 11.37% |

The default sampled budget remains the fastest approximate mode in the Double Torus sweep, with higher force error. At a similar latency budget, 100,000 particles with GPU theta 0.75 took 3.55 ms with 3.14% relative p95 error. Sampling 6,000 sources took 3.32 ms with 7.99% p95 error. At comparable error, theta 1.0 took 2.46 ms with 8.13% p95 versus 3.32 ms with 7.99% for 6,000 samples. At 250,000, theta 0.75 took 7.77 ms with 3.23% p95 versus 60.00 ms with 3.17% for 48,000 samples. These comparisons use the same snapshot and targets. Higher theta can perform worse than sampling on some distributions, as the Two Clusters row shows.

## Practical rate budgets

Highest **tested** Double Torus count satisfying the indicated compute-only p95 wall-time budget. This includes algorithm work and host overhead. Refer to the viewer results for rates with presentation and music active.

| Mode | 120 steps/s | 60 steps/s | 30 steps/s |
| --- | ---: | ---: | ---: |
| Direct | 25,000 | 50,000 | 50,000 sweep limit |
| Stratified 3,000 | 250,000 | 1,000,000 | 1,000,000 sweep limit |
| Hybrid θ 0.75 | 100,000 | 250,000 | 250,000 |
| GPU θ 0.75 | 100,000 | 250,000 | 500,000 |
| GPU θ 1.0 | 250,000 | 500,000 | 1,000,000 |

## Engineering experiments

- [Initial traversal and build](Benchmarks/baseline.csv) used spatial target order with indirect fetches in leaves. [Packing](Benchmarks/packed.csv) made leaf input contiguous and reduced the 100,000-particle native force phase from 4.13 to 2.71 ms, including the pack dispatch. It adds 16 bytes per particle. The measurement establishes the net effect of the layout change. It does not isolate cache hit or SIMD occupancy.
- The [parallel-root trial](Benchmarks/parallel-root.csv) spread root partition across 1,024-particle tiles. Its 100,000-particle GPU build phase improved from 1.76 to 0.73 ms. The final build ran at 0.82 ms in the 24-repeat sweep. Host encoding across the native phases was 0.035 ms at that count.
- Leaf-size budgeting reduced native allocated buffer payload from about 17.21 MB to 9.16 MB at 100,000 particles. At one million, the native payload is 91.45 MB. At that count the θ 0.75 tree and force phases averaged 13.70 and 22.10 ms. Integration is comparatively small. Increasing leaf capacity changes the construction/traversal trade-off across shapes and theta. See the 50,000-particle leaf/depth sweep in the raw CSV.
- The next performance targets are the largest remaining upper-level partitions and the direct work in dense leaves. Improving far-field approximation or traversing groups of nearby targets could reduce per-target traversal. The benchmark did not collect hardware counters for SIMD, cache or bandwidth.

## Audio-reactive viewer

Native MetalKit window at 1,920 × 1,200 drawable pixels, with the usual camera, preset scale, prepared audio and audio-clock-driven gravity. Each row below uses the same Double Torus initialisation and 15-second clip. Machine and app overhead can vary slightly between runs. All five shapes were also exercised at 30,000 in the raw viewer data.

| Particles | Algorithm | Actual presented FPS | Completed steps/s | Mean render GPU ms |
| ---: | --- | ---: | ---: | ---: |
| 30,000 | Direct | 60.0 | 60.0 | 0.06 |
| 30,000 | Stratified | 59.7 | 59.7 | 0.28 |
| 30,000 | Hybrid | 59.9 | 60.2 | 0.25 |
| 30,000 | GPU tree | 60.1 | 60.0 | 0.18 |
| 100,000 | Stratified | 60.0 | 60.0 | 0.43 |
| 100,000 | Hybrid | 60.0 | 59.4 | 0.55 |
| 100,000 | GPU tree | 59.8 | 59.8 | 0.27 |
| 500,000 | Stratified | 59.9 | 60.0 | 0.99 |
| 500,000 | GPU tree | 45.9 | 32.4 | 1.13 |
| 1,000,000 | GPU tree | 24.1 | 15.9 | 2.74 |

The engaged audio gravity multiplier was about 1.053–1.107 during the measured interval. The viewer demonstrated better initial force accuracy at near-refresh-cap presentation with 100,000 particles, without a measurable FPS advantage over stratified. At 500,000 and one million the native tree competes for time on the same GPU as the viewer, while backpressure drops simulation updates to keep the audio-clock path from queuing indefinitely. The viewer test records presentation and audio-driven submissions. It does not measure perceived speaker-to-screen synchronisation.

**Defaults.** Keep stratified 3,000 for opening the original interactive experience and use the GPU-tree balanced preset at theta 0.75 for general approximation fidelity. For a stricter accuracy budget, theta 0.5 improved p95 error across all five tested shapes, with the largest cost on dense Two Clusters. At 50,000 on Double Torus, leaf 16 modestly improved the best measured median from about 1.50 to 1.42 ms. Leaf 24 kept allocation lower and performance close, so it remains the preset default. Use direct as the exact reference and for small systems where its lower dispatch cost helps.
