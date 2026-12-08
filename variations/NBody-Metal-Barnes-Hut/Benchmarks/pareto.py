#!/usr/bin/env python3
"""Compute the empirical latency / relative p95 force error frontier per count."""
import csv
from pathlib import Path
import sys

root = Path(__file__).resolve().parent
fields = ["n", "mode", "theta", "samples", "leaf", "depth", "median_ms", "rel_p95"]
with (root / "audit-compute.csv").open() as f:
    rows = [r for r in csv.DictReader(f) if r["shape"] == "Double Torus"]
with (root / "audit-reference.csv").open() as f:
    rows.extend(csv.DictReader(f))

def metrics(row):
    # Work at report precision so FP32 summation noise does not put two
    # numerically equivalent force configurations on the frontier.
    return round(float(row["median_ms"]), 3), round(float(row["rel_p95"]), 4)

writer = csv.DictWriter(sys.stdout, fieldnames=fields, extrasaction="ignore", lineterminator="\n")
writer.writeheader()
for n in sorted({int(r["n"]) for r in rows}):
    best_error = float("inf")
    for row in sorted((r for r in rows if int(r["n"]) == n), key=metrics):
        _, error = metrics(row)
        if error < best_error:
            writer.writerow(row)
            best_error = error
