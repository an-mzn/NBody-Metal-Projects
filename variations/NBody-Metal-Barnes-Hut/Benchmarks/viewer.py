#!/usr/bin/env python3
"""Run the visible MetalKit viewer with normal audio modulation and presented-frame timing."""
import argparse
import csv
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
HEADER = ("mode_id n shape_id pixel_width pixel_height seconds presented_frames presented_fps "
          "completed_steps steps_per_s render_gpu_ms audio_steps min_music_gravity max_music_gravity")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("audio", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--quick", action="store_true")
    args = parser.parse_args()
    cases = [(0, 30000, 0), (1, 30000, 1), (2, 30000, 2), (3, 30000, 3), (3, 30000, 4)]
    if not args.quick:
        cases += [(mode, n, 0) for n in (30000, 100000) for mode in (0, 1, 2, 3)
                  if (mode, n) not in ((0, 30000), (1, 100000))]
        cases += [(0, 500000, 0), (3, 500000, 0), (3, 1000000, 0)]
    with args.output.open("w") as output:
        writer = csv.writer(output, lineterminator="\n")
        writer.writerow(HEADER.split())
        for mode, n, shape in cases:
            env = dict(os.environ, NBODY_VISUAL_AUDIO=str(args.audio.resolve()),
                       NBODY_VISUAL_MODE=str(mode), NBODY_VISUAL_COUNT=str(n),
                       NBODY_VISUAL_SHAPE=str(shape), NBODY_VISUAL_TREE="0")
            try:
                result = subprocess.check_output(["./NBodyApp"], env=env, cwd=ROOT, text=True, timeout=65)
                row = next(line for line in result.splitlines() if line.startswith("VISUAL,"))
                writer.writerow(row.split(",")[1:])
                output.flush()
            except (subprocess.TimeoutExpired, subprocess.CalledProcessError, StopIteration) as e:
                print(f"Skipped {mode=} {n=} {shape=}: {e}", file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
