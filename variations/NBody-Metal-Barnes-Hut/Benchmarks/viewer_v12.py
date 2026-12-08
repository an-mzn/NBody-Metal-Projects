#!/usr/bin/env python3
"""Measure the original V12 viewer in a temporary copy with timing probes."""
import argparse
import csv
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LEGACY = ROOT.parent / "NBody-Metal-Shape-Choreography"


def replace(file, old, new):
    source = file.read_text()
    if source.count(old) != 1:
        raise RuntimeError(f"V12 probe pattern changed in {file.name}: {old!r}")
    file.write_text(source.replace(old, new))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("audio", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="nbody-v12-viewer-") as tmp:
        root = Path(tmp)
        project = root / "variations" / LEGACY.name
        shutil.copytree(LEGACY, project, ignore=shutil.ignore_patterns(
            "*.air", "*.metallib", "NBody", "NBodyApp", "NBodyViewer.app"))
        shutil.copy2(ROOT.parent.parent / "build_progress.sh", root)

        header = project / "Source/Renderer.hpp"
        replace(header, "#pragma once", "#pragma once\n#include <atomic>\n#include <memory>")
        replace(header, "class Renderer {", """class Renderer {
public:
    std::shared_ptr<std::atomic_uint64_t> auditCompletions =
        std::make_shared<std::atomic_uint64_t>(0);
""")
        renderer = project / "Source/Renderer.mm"
        replace(renderer, "        dispatch_semaphore_t semaphore = inFlightSteps_;", """
        dispatch_semaphore_t semaphore = inFlightSteps_;
        auto count = auditCompletions;""")
        replace(renderer, "            dispatch_semaphore_signal(semaphore);", """
            if (completedBuffer.status == MTLCommandBufferStatusCompleted)
                count->fetch_add(1, std::memory_order_relaxed);
            dispatch_semaphore_signal(semaphore);""")
        app = project / "App/AppDelegate.mm"
        replace(app, "@interface ViewDelegate :", """static std::atomic_uint64_t auditPresented{0};

@interface ViewDelegate :""")
        replace(app, "  [cb presentDrawable:drawable];", """
  [drawable addPresentedHandler:^(id<MTLDrawable> frame) {
    if (frame.presentedTime > 0) auditPresented.fetch_add(1, std::memory_order_relaxed);
  }];
  [cb presentDrawable:drawable];""")
        replace(app, '            NSApp.keyWindow.title = [NSString stringWithFormat:@"Ready — press Space — %@", url.lastPathComponent];',
                '''            NSApp.keyWindow.title = [NSString stringWithFormat:@"Ready — press Space — %@", url.lastPathComponent];
            [owner togglePause];''')
        replace(app, '    NSLog(@"Could not play audio file: %@", error);\n    return NO;\n  }\n  return YES;', '''    NSLog(@"Could not play audio file: %@", error);
    return NO;
  }
  auto steps = _sim->auditCompletions;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    auto first = auditPresented.load();
    auto firstSteps = steps->load();
    double start = [AVAudioTime secondsForHostTime:mach_absolute_time()];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      double seconds = [AVAudioTime secondsForHostTime:mach_absolute_time()] - start;
      auto frames = auditPresented.load()-first;
      auto completed = steps->load()-firstSteps;
      printf("V12,%u,%.0f,%.0f,%.6f,%llu,%.6f,%llu,%.6f\\n", self.N,
             self.view.drawableSize.width, self.view.drawableSize.height, seconds,
             (unsigned long long)frames, frames/seconds,
             (unsigned long long)completed, completed/seconds);
      fflush(stdout);
      [NSApp terminate:nil];
    });
  });
  return YES;''')
        a = app.read_text()
        start = a.index("  if (!presentLaunchPrompt(YES, 30000")
        stop = a.index("  self.selectedAudioURL", start)
        a = a[:start] + '''  NSDictionary *env = NSProcessInfo.processInfo.environment;
  particleCount = [env[@"NBODY_AUDIT_COUNT"] intValue];
  selectedAudioURL = [NSURL fileURLWithPath:env[@"NBODY_AUDIT_AUDIO"]];
''' + a[stop:]
        app.write_text(a)
        subprocess.run(["./build.sh", "--viewer"], cwd=project, check=True)
        with args.output.open("w") as output:
            writer = csv.writer(output, lineterminator="\n")
            writer.writerow("mode n width height seconds presented_frames presented_fps completed_steps steps_per_s".split())
            for n in (30000, 100000, 500000):
                result = subprocess.check_output(
                    ["./NBodyApp"], text=True, cwd=project, timeout=65,
                    env=dict(os.environ, NBODY_AUDIT_COUNT=str(n),
                             NBODY_AUDIT_AUDIO=str(args.audio.resolve())))
                writer.writerow(next(line for line in result.splitlines() if line.startswith("V12,")).split(","))
                output.flush()


if __name__ == "__main__":
    main()
