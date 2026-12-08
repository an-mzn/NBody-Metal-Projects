#!/usr/bin/env python3
"""Run guarded, deterministic sweeps after ./build.sh."""
import argparse
import csv
import itertools
from pathlib import Path
import subprocess
import sys

HEADER = """mode n shape seed theta leaf depth samples repeats targets resident_buffer_bytes
mean_ms median_ms p95_ms steps_per_s cpu_tree_ms gpu_tree_ms gpu_force_ms gpu_integration_ms
profile_encode_ms profile_gpu_total_ms profile_total_ms abs_rms abs_median abs_p95 abs_max rel_rms
rel_median rel_p95 rel_max relative_floor""".split()
ROOT = Path(__file__).resolve().parents[1]


def configs(quick):
    counts = [1000, 5000, 10000, 25000, 50000, 100000, 250000, 500000, 1000000]
    for n in counts[:6] if quick else counts:
        for mode in ("direct", "sampled", "hybrid", "native"):
            if mode == "direct" and n > 50000:
                continue
            yield mode, n, .75, 24, 16, 3000, 0
    if quick:
        return
    for n, mode in itertools.product((2000, 3000, 7500), ("direct", "hybrid", "native")):
        yield mode, n, .75, 24, 16, 3000, 0
    for n, samples in itertools.product((50000, 100000, 250000), (1000, 6000, 12000, 24000, 48000)):
        yield "sampled", n, .75, 24, 16, samples, 0
    for n, theta in itertools.product((100000, 250000, 500000, 1000000), (.5, 1.0)):
        yield "native", n, theta, 24, 16, 3000, 0
    for mode, shape, theta in itertools.product(
            ("hybrid", "native"), range(5), (.25, .5, .75, 1.0)):
        yield mode, 25000, theta, 24, 16, 3000, shape
    for shape, samples in itertools.product(range(5), (256, 1000, 3000, 12000)):
        yield "sampled", 25000, .75, 24, 16, samples, shape
    for leaf, depth in itertools.product((8, 16, 24, 48, 96), (8, 12, 16)):
        for mode in ("hybrid", "native"):
            yield mode, 50000, .75, leaf, depth, 3000, 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--quick", action="store_true")
    parser.add_argument("--repeats", type=int, default=12)
    args = parser.parse_args()
    with args.output.open("w") as output:
        writer = csv.writer(output, lineterminator="\n")
        writer.writerow(HEADER)
        for mode, n, theta, leaf, depth, samples, shape in dict.fromkeys(configs(args.quick)):
            command = ["./NBody", *map(str, (n, mode, theta, leaf, depth, samples, shape, args.repeats, 42))]
            try:
                row = subprocess.check_output(command, text=True, timeout=35, cwd=ROOT)
                writer.writerow(next(csv.reader(row.splitlines())))
                output.flush()
            except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as e:
                print(f"Skipped {command}: {e}", file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
