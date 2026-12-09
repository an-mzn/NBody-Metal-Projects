#import <Foundation/Foundation.h>
#include "Source/Renderer.hpp"
#include "Source/Sim.hpp"
#include <algorithm>
#include <charconv>
#include <cstdio>
#include <numeric>
#include <string_view>

static double percentile(const std::vector<double>& sorted, double p) {
    return sorted[size_t(std::ceil(p*sorted.size()))-1];
}

static double length(Acceleration a) {
    return std::sqrt(a[0]*a[0]+a[1]*a[1]+a[2]*a[2]);
}

static uint32_t readUnsigned(std::string_view text) {
    uint32_t value;
    const auto result = std::from_chars(text.data(), text.data()+text.size(), value);
    if (result.ec != std::errc{} || result.ptr != text.data()+text.size())
        throw std::invalid_argument("Expected an unsigned integer");
    return value;
}

static float readAngle(const char* text) {
    char* end;
    float result = std::strtof(text, &end);
    if (end == text || *end != '\0') throw std::invalid_argument("Expected a theta value");
    return result;
}

int main(int argc, const char** argv) {
    @autoreleasepool {
        try {
            uint32_t n = argc > 1 ? readUnsigned(argv[1]) : 10000;
            std::string_view algorithm = argc > 2 ? argv[2] : "native";
            ForceConfig c;
            if (algorithm == "direct") c.mode = ForceMode::Direct;
            else if (algorithm == "sampled") c.mode = ForceMode::Sampled;
            else if (algorithm == "hybrid") c.mode = ForceMode::Hybrid;
            else if (algorithm == "native") c.mode = ForceMode::Native;
            else throw std::invalid_argument("Use direct, sampled, hybrid or native");
            c.theta = argc > 3 ? readAngle(argv[3]) : .75f;
            c.leaf = argc > 4 ? readUnsigned(argv[4]) : 24;
            c.depth = argc > 5 ? readUnsigned(argv[5]) : 16;
            c.samples = argc > 6 ? readUnsigned(argv[6]) : 3000;
            uint32_t shape = argc > 7 ? readUnsigned(argv[7]) : 0;
            uint32_t repetitions = argc > 8 ? readUnsigned(argv[8]) : 12;
            uint32_t seed = argc > 9 ? readUnsigned(argv[9]) : 42;
            c.controlled = true;
            if (argc > 10 || !c.valid() || !n || n > 1000000 || shape >= startingShapeCount ||
                !repetitions || repetitions > 1000 || (c.mode == ForceMode::Direct && n > 50000))
                throw std::invalid_argument("Configuration out of range (direct limit is 50,000)");
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            Renderer renderer(device, [NSURL fileURLWithPath:@"Shaders/nbody.metallib"], n, c);
            auto state = makeInit(n, seed, StartingShape(shape));
            renderer.uploadInitialData(state.posXYZW.data(), state.velXYZW.data(), state.mass.data());

            // Accuracy always uses the initial snapshot and the same target sample across modes.
            renderer.step(0);
            const float* a = static_cast<const float*>(renderer.accelerationBuffer().contents);
            std::mt19937 rng(seed ^ 0x6c3584a9);
            std::vector<uint32_t> targets(n);
            std::iota(targets.begin(), targets.end(), 0);
            std::shuffle(targets.begin(), targets.end(), rng);
            targets.resize(std::min(n, 128u));
            std::vector<Acceleration> reference;
            double referenceSquare = 0;
            for (uint32_t i : targets) {
                reference.push_back(directForce(state.posXYZW.data(), state.mass.data(), n, i));
                referenceSquare += std::pow(length(reference.back()), 2);
            }
            const double referenceRms = std::sqrt(referenceSquare/targets.size());
            const double floor = std::max(1e-12, 1e-3*referenceRms);
            std::vector<double> absolute, relative;
            double square = 0, relativeSquare = 0;
            for (size_t j = 0; j < targets.size(); ++j) {
                uint32_t i = targets[j];
                const auto& ref = reference[j];
                double error = length({a[4*i]-ref[0], a[4*i+1]-ref[1], a[4*i+2]-ref[2]});
                if (!std::isfinite(error)) throw std::runtime_error("Non-finite GPU force");
                absolute.push_back(error);
                relative.push_back(error/std::max(floor, length(ref)));
                square += error*error;
                relativeSquare += relative.back()*relative.back();
            }
            std::sort(absolute.begin(), absolute.end());
            std::sort(relative.begin(), relative.end());

            constexpr float dt = .008f;
            for (int i = 0; i < 6; ++i) renderer.step(dt);
            std::vector<double> total;
            StepTiming sums;
            for (uint32_t i = 0; i < repetitions; ++i) total.push_back(renderer.step(dt));
            renderer.uploadInitialData(state.posXYZW.data(), state.velXYZW.data(), state.mass.data());
            for (int i = 0; i < 6; ++i) renderer.step(dt);
            for (uint32_t i = 0; i < repetitions; ++i) {
                StepTiming row;
                renderer.step(dt, true, 1, 0, &row);
                sums.cpuTree += row.cpuTree;
                sums.gpuTree += row.gpuTree;
                sums.force += row.force;
                sums.integration += row.integration;
                sums.encode += row.encode;
                sums.gpu += row.gpu;
                sums.total += row.total;
            }
            std::sort(total.begin(), total.end());
            const double mean = std::accumulate(total.begin(), total.end(), 0.0)/repetitions;
            printf("%s,%u,%s,%u,%.3f,%u,%u,%u,%u,%zu,%llu", algorithm.data(), n,
                   startingShapeName(StartingShape(shape)), seed, c.theta, c.leaf, c.depth,
                   c.samples, repetitions, targets.size(), static_cast<unsigned long long>(renderer.allocatedBytes()));
            for (double x : {mean, percentile(total,.5), percentile(total,.95), 1000/mean,
                             sums.cpuTree/repetitions, sums.gpuTree/repetitions, sums.force/repetitions,
                             sums.integration/repetitions, sums.encode/repetitions, sums.gpu/repetitions,
                             sums.total/repetitions,
                             std::sqrt(square/targets.size()), percentile(absolute,.5), percentile(absolute,.95),
                             absolute.back(), std::sqrt(relativeSquare/targets.size()), percentile(relative,.5),
                             percentile(relative,.95), relative.back(), floor})
                printf(",%.9g", x);
            puts("");
            return 0;
        } catch (const std::exception& e) {
            fprintf(stderr, "%s\nUsage: ./NBody [count [mode [theta [leaf [depth [samples [shape 0–5 [repetitions [seed]]]]]]]]]\n", e.what());
            return 1;
        }
    }
}
