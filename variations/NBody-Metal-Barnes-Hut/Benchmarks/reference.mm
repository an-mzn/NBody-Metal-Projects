#import <Foundation/Foundation.h>
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <numeric>
#include <string_view>
#include "../Source/Octree.hpp"

// Compile the unchanged Variation 12 host and initializer into this audit driver.
#include "../../NBody-Metal-Shape-Choreography/Source/Renderer.mm"
#include "../../NBody-Metal-Shape-Choreography/Source/Sim.hpp"

using Clock = std::chrono::steady_clock;

static double msSince(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now()-start).count();
}

int main(int argc, const char** argv) {
    @autoreleasepool {
        if (argc != 4) return 2;
        const uint32_t n = std::stoul(argv[2]);
        const int samples = std::stoi(argv[3]);
        const bool cpu = std::string_view(argv[1]) == "cpu";
        if ((!cpu && std::string_view(argv[1]) != "v12") || !n || n > 1000000 ||
            (cpu && n > 50000) || samples < 3 || samples > 100) return 2;

        auto initial = makeInit(n, 42, StartingShape::DoubleTorus);
        auto state = initial;
        std::unique_ptr<Renderer> legacy;
        Octree tree;
        ForceConfig options;
        std::vector<Acceleration> snapshot(n);
        double maxPositionDiff = 0;
        if (!cpu) {
            auto device = MTLCreateSystemDefaultDevice();
            if (!device) return 2;
            legacy = std::make_unique<Renderer>(device, [NSURL fileURLWithPath:@"audit-v12.metallib"], n);
            // With zero positions perturbation from velocity, dt=1 yields p'=p+a.
            // Instead centre the velocity at -p, so p' encodes acceleration directly.
            for (uint32_t i = 0; i < 4*n; ++i) state.velXYZW[i] = -state.posXYZW[i];
            legacy->uploadInitialData(initial.posXYZW.data(), state.velXYZW.data(), initial.mass.data());
            legacy->step(1, true, 1, 0);
            auto* values = static_cast<const float*>(legacy->positionBuffer().contents);
            for (uint32_t i = 0; i < n; ++i)
                for (unsigned k = 0; k < 3; ++k) snapshot[i][k] = values[4*i+k];
            legacy->uploadInitialData(initial.posXYZW.data(), initial.velXYZW.data(), initial.mass.data());
            // Check one ordinary modulated step against the audit's independent
            // CPU reconstruction of the legacy sampled force and central term.
            constexpr float dt = .008f, modulation = 1.12f, central = 1.37f;
            legacy->step(dt, true, modulation, central);
            values = static_cast<const float*>(legacy->positionBuffer().contents);
            for (uint32_t i = 0; i < n; ++i) {
                const float* p = initial.posXYZW.data()+4*i;
                double r2 = double(p[0])*p[0]+double(p[1])*p[1]+double(p[2])*p[2];
                double scale = n*1e-4*(0.12/std::pow(r2+0.65*0.65,1.5)+0.18/std::pow(r2+4,1.5));
                for (unsigned k = 0; k < 3; ++k) {
                    double expected = p[k] + dt*(initial.velXYZW[4*i+k]
                        + dt*modulation*(snapshot[i][k]-central*scale*p[k]));
                    maxPositionDiff = std::max(maxPositionDiff, std::abs(expected-values[4*i+k]));
                }
            }
            legacy->uploadInitialData(initial.posXYZW.data(), initial.velXYZW.data(), initial.mass.data());
        } else {
            tree.build(initial.posXYZW.data(), initial.mass.data(), n, options);
            for (uint32_t i = 0; i < n; ++i)
                snapshot[i] = tree.force(initial.posXYZW.data(), initial.mass.data(), i, options.theta);
        }
        auto step = [&](double* phases) {
            constexpr float dt = .008f;
            if (!cpu) {
                auto start = Clock::now();
                legacy->step(dt, true, 1, 0);
                return msSince(start);
            }
            auto start = Clock::now();
            tree.build(state.posXYZW.data(), state.mass.data(), n, options);
            auto force = Clock::now();
            std::vector<Acceleration> acceleration(n);
            for (uint32_t i = 0; i < n; ++i)
                acceleration[i] = tree.force(state.posXYZW.data(), state.mass.data(), i, options.theta);
            auto integrate = Clock::now();
            for (uint32_t i = 0; i < n; ++i)
                for (unsigned k = 0; k < 3; ++k) {
                    auto j = 4*i+k;
                    state.velXYZW[j] += acceleration[i][k]*dt;
                    state.posXYZW[j] += state.velXYZW[j]*dt;
                }
            auto duration = msSince(start);
            if (phases) {
                phases[0] += std::chrono::duration<double,std::milli>(force-start).count();
                phases[1] += std::chrono::duration<double,std::milli>(integrate-force).count();
                phases[2] += msSince(integrate);
            }
            return duration;
        };
        std::vector<uint32_t> targets(n);
        std::iota(targets.begin(), targets.end(), 0);
        std::mt19937 rng(42 ^ 0x6c3584a9);
        std::shuffle(targets.begin(),targets.end(),rng);
        targets.resize(std::min(n,128u));
        auto magnitude = [](Acceleration a) { return std::hypot(a[0],a[1],a[2]); };
        std::vector<double> norms, errors, relative;
        double squares=0, errorSquares=0, relativeSquares=0;
        for (auto i : targets) {
            auto ref = directForce(initial.posXYZW.data(),initial.mass.data(),n,i);
            double norm = magnitude(ref);
            double error = magnitude({snapshot[i][0]-ref[0],snapshot[i][1]-ref[1],snapshot[i][2]-ref[2]});
            squares += norm*norm;
            errorSquares += error*error;
            norms.push_back(norm);
            errors.push_back(error);
        }
        double floor = std::max(1e-12, 1e-3*std::sqrt(squares/targets.size()));
        for (size_t i=0; i<targets.size(); ++i) {
            double r=errors[i]/std::max(floor,norms[i]);
            relative.push_back(r);
            relativeSquares+=r*r;
        }
        std::sort(errors.begin(),errors.end());
        std::sort(relative.begin(),relative.end());
        state = initial;
        for (int i=0; i<6; ++i) step(nullptr);
        double phases[3]{};
        std::vector<double> timings;
        for (int i=0; i<samples; ++i) timings.push_back(step(phases));
        std::sort(timings.begin(),timings.end());
        auto p = [](const std::vector<double>& v,double q) { return v[size_t(std::ceil(q*v.size()))-1]; };
        double mean = std::accumulate(timings.begin(),timings.end(),0.0)/samples;
        printf("%s,%u,%d,%.9g,%.9g,%.9g,%.9g,",argv[1],n,samples,mean,p(timings,.5),p(timings,.95),1000/mean);
        if (cpu) printf("%.9g,%.9g,%.9g,",phases[0]/samples,phases[1]/samples,phases[2]/samples);
        else printf(",,,");
        printf("%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,%.9g,%.9g\n",
               std::sqrt(errorSquares/targets.size()),p(errors,.5),p(errors,.95),errors.back(),
               std::sqrt(relativeSquares/targets.size()),p(relative,.5),p(relative,.95),relative.back(),maxPositionDiff);
        return 0;
    }
}
