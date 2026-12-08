#import <Foundation/Foundation.h>
#include "../Source/Renderer.hpp"
#include "../Source/Sim.hpp"
#include <algorithm>
#include <cassert>
#include <cstring>
#include <functional>
#include <numeric>
#include <limits>

static void verifyTree(const Renderer& r, const SimInit& state, ForceConfig config) {
    const uint32_t n = uint32_t(state.mass.size());
    const auto* nodes = static_cast<const TreeNode*>(r.treeBuffer().contents);
    const auto* order = static_cast<const uint32_t*>(r.treeOrderBuffer().contents);
    const size_t capacity = r.treeBuffer().length/sizeof(TreeNode);
    std::vector<bool> seen(n), visited(capacity);
    std::function<void(uint32_t,uint32_t)> checkNode = [&](uint32_t i, uint32_t depth) {
        assert(i < capacity && !visited[i] && depth <= config.depth);
        visited[i] = true;
        const auto& node = nodes[i];
        assert(node.begin < node.end && node.end <= n);
        for (uint32_t j = node.begin; j < node.end; ++j) {
            assert(order[j] < n);
            for (unsigned k = 0; k < 3; ++k)
                assert(std::abs(state.posXYZW[4*order[j]+k]-node.cube[k]) <= node.cube[3]+2e-6f);
        }
        double mass = 0, moment[3]{};
        if (node.child == noNode) {
            for (uint32_t j = node.begin; j < node.end; ++j) {
                uint32_t id = order[j];
                assert(!seen[id]);
                seen[id] = true;
                mass += state.mass[id];
                for (unsigned k = 0; k < 3; ++k)
                    moment[k] += double(state.mass[id])*state.posXYZW[4*id+k];
            }
        } else {
            uint32_t cursor = node.begin, children = 0;
            for (uint32_t child = node.child; child != node.escape; child = nodes[child].escape) {
                assert(++children <= 8);
                checkNode(child, depth+1);
                const auto& b = nodes[child];
                assert(b.begin == cursor);
                cursor = b.end;
                mass += b.massMoment[3];
                for (unsigned k = 0; k < 3; ++k)
                    moment[k] += double(b.massMoment[3])*b.massMoment[k];
            }
            assert(cursor == node.end);
        }
        assert(std::abs(mass-node.massMoment[3]) <= 3e-6*mass);
        for (unsigned k = 0; k < 3; ++k)
            assert(std::abs(moment[k]/mass-node.massMoment[k]) <= 3e-6);
    };
    assert(nodes[0].begin == 0 && nodes[0].end == n && nodes[0].escape == noNode);
    checkNode(0, 0);
    assert(std::all_of(seen.begin(), seen.end(), [](bool v){ return v; }));
}

static float maxError(const float* gpu, const std::vector<Acceleration>& expected,
                      const std::vector<uint32_t>& targets) {
    float max = 0;
    for (size_t t = 0; t < targets.size(); ++t) {
        const auto& ref = expected[t];
        uint32_t i = targets[t];
        for (unsigned k = 0; k < 3; ++k) {
            assert(std::isfinite(gpu[4*i+k]));
            max = std::max(max, float(std::abs(gpu[4*i+k]-ref[k])));
        }
        assert(gpu[4*i+3] == 0);
    }
    return max;
}

static void test(id<MTLDevice> device, NSURL* lib, SimInit state, uint32_t depth, uint32_t leaf) {
    uint32_t n = uint32_t(state.mass.size());
    std::vector<uint32_t> targets(n);
    std::iota(targets.begin(), targets.end(), 0);
    if (n > 1024) {
        std::mt19937 rng(42);
        std::shuffle(targets.begin(), targets.end(), rng);
        targets.resize(128);
    }
    std::vector<Acceleration> direct;
    for (uint32_t i : targets) direct.push_back(directForce(state.posXYZW.data(), state.mass.data(), n, i));
    double scale = std::max(1.0, double(n)/1024);
    for (ForceMode mode : {ForceMode::Direct, ForceMode::Sampled, ForceMode::Hybrid, ForceMode::Native}) {
        if (n > 1024 && mode != ForceMode::Native) continue;
        ForceConfig c;
        c.mode = mode;
        c.samples = 193;
        c.depth = depth;
        c.leaf = leaf;
        c.theta = 0;
        c.controlled = true;
        Renderer r(device, lib, n, c);
        r.uploadInitialData(state.posXYZW.data(), state.velXYZW.data(), state.mass.data());
        r.step(0);
        const auto* gpu = static_cast<const float*>(r.accelerationBuffer().contents);
        if (mode == ForceMode::Sampled && n > c.samples) {
            // Independent host reconstruction of the deterministic strata.
            std::vector<float> pos, mass;
            for (uint32_t j = 0; j < c.samples; ++j) {
                uint32_t begin = uint64_t(j)*n/c.samples, end = uint64_t(j+1)*n/c.samples;
                uint32_t hash = j*747796405u+2891336453u;
                hash = ((hash >> ((hash >> 28)+4)) ^ hash)*277803737u;
                hash ^= hash >> 22;
                uint32_t id = begin+hash%(end-begin);
                pos.insert(pos.end(), state.posXYZW.begin()+4*id, state.posXYZW.begin()+4*id+4);
                mass.push_back(state.mass[id]*float(n)/c.samples);
            }
            std::vector<Acceleration> sampled;
            for (uint32_t id : targets) {
                auto p = pos;
                p.insert(p.end(), state.posXYZW.begin()+4*id, state.posXYZW.begin()+4*id+4);
                auto m = mass;
                m.push_back(1);
                sampled.push_back(directForce(p.data(), m.data(), c.samples+1, c.samples));
            }
            assert(maxError(gpu, sampled, targets) < 1e-5*scale);
        } else assert(maxError(gpu, direct, targets) < 1.5e-5*scale);
        if (!r.treeBuffer()) continue;
        verifyTree(r, state, c);
        // Move across octant boundaries. Rebuild from the GPU-written positions.
        assert(r.step(.02f, false) >= 0);
        r.step(0);
        auto evolved = state;
        memcpy(evolved.posXYZW.data(), r.positionBuffer().contents, 16*n);
        verifyTree(r, evolved, c);
        if (n > 1024) continue;
        for (float theta : {.25f, .5f, .75f, 1.0f}) {
            c.theta = theta;
            Renderer approximate(device, lib, n, c);
            approximate.uploadInitialData(evolved.posXYZW.data(), evolved.velXYZW.data(), evolved.mass.data());
            approximate.step(0);
            Octree tree;
            tree.build(evolved.posXYZW.data(), evolved.mass.data(), n, c);
            std::vector<Acceleration> ref;
            for (uint32_t i : targets)
                ref.push_back(tree.force(evolved.posXYZW.data(), evolved.mass.data(), i, theta));
            assert(maxError(static_cast<const float*>(approximate.accelerationBuffer().contents), ref, targets) < 1e-5);
        }
    }
}

static void checkOrbit(id<MTLDevice> device, NSURL* lib) {
    const float positions[] = {-.5f,0,0,0, .5f,0,0,0};
    const float masses[] = {1,1};
    const float speed = float(std::sqrt(.5e-4/std::pow(1.1,1.5)));
    const float velocities[] = {0,-speed,0,0, 0,speed,0,0};
    const double energy = double(speed)*speed - 1e-4/std::sqrt(1.1);
    for (ForceMode mode : {ForceMode::Direct, ForceMode::Native}) {
        ForceConfig config;
        config.mode = mode;
        config.controlled = true;
        config.leaf = 1;
        Renderer renderer(device, lib, 2, config);
        renderer.uploadInitialData(positions, velocities, masses);
        for (int i = 0; i < 200; ++i) renderer.step(.05f);
        auto* p = static_cast<const float*>(renderer.positionBuffer().contents);
        auto* v = static_cast<const float*>(renderer.velocityBuffer().contents);
        double kinetic = 0, r2 = 0;
        for (int k = 0; k < 3; ++k) {
            kinetic += .5*(double(v[k])*v[k] + double(v[k+4])*v[k+4]);
            r2 += std::pow(double(p[k+4])-p[k], 2);
            assert(std::abs(v[k]+v[k+4]) < 1e-8);
        }
        const double evolved = kinetic - 1e-4/std::sqrt(r2+.1);
        assert(std::abs((evolved-energy)/energy) < 1e-4);
        assert(std::abs(p[1]) > .01f);
    }
}

// Independently exercise the external potential and the full integrated step.
// Symmetry makes the acceleration formula explicit and checks target identity.
static void auditModulatedStep(id<MTLDevice> device, NSURL* lib) {
    const float p[]{-1,0,0,0, 1,0,0,0};
    const float v[]{0,.1f,0,0, 0,-.1f,0,0};
    constexpr float dt=.02f, gravity=1.13f, central=1.37f;
    for (auto mode : {ForceMode::Sampled, ForceMode::Direct, ForceMode::Hybrid, ForceMode::Native}) {
        ForceConfig c;
        c.mode=mode;
        c.leaf=1;
        Renderer r(device,lib,2,c);
        const float unitMass[]{1,1};
        r.uploadInitialData(p,v,unitMass);
        r.step(dt,true,gravity,central);
        auto* actualP=static_cast<const float*>(r.positionBuffer().contents);
        auto* actualV=static_cast<const float*>(r.velocityBuffer().contents);
        double k=2e-4*(.12/std::pow(1+.65*.65,1.5)+.18/std::pow(5,1.5));
        for (unsigned i=0;i<2;++i) {
            double force=-p[4*i]*(2e-4/std::pow(4.1,1.5)+central*k);
            assert(std::abs(actualV[4*i]-gravity*dt*force)<1e-10);
            assert(std::abs(actualP[4*i]-(p[4*i]+gravity*dt*dt*force))<1e-7);
        }
        auto invalid = std::array<float,2>{2, std::numeric_limits<float>::denorm_min()};
        try { r.uploadInitialData(p,v,invalid.data()); assert(false); }
        catch (const std::invalid_argument&) {}
    }
}

int main() {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device);
        NSURL* lib = [NSURL fileURLWithPath:@"Shaders/nbody.metallib"];
        printf("Metal GPU: %s, max buffer %llu bytes, max threadgroup memory %lu bytes\n",
               device.name.UTF8String, static_cast<unsigned long long>(device.maxBufferLength),
               static_cast<unsigned long>(device.maxThreadgroupMemoryLength));
        for (uint32_t n : {1u, 2u, 257u, 513u}) {
            for (uint32_t shape = 0; shape < startingShapeCount; ++shape) {
                auto s = makeInit(n, 42, StartingShape(shape));
                for (uint32_t i = 0; i < n; ++i) s.mass[i] = .25f + i%7;
                test(device, lib, s, 16, 8);
            }
        }
        auto s = makeInit(259);
        std::fill(s.posXYZW.begin(), s.posXYZW.end(), 0);
        test(device, lib, s, 24, 1);
        s.posXYZW[4] = -1;
        s.posXYZW[8] = 1;
        s.velXYZW[0] = 2;
        test(device, lib, s, 24, 1);
        test(device, lib, s, 0, 1);
        // Tiny depth-first clusters can consume the entire allocation with unary chains.
        auto tiny = makeInit(3);
        std::fill(tiny.posXYZW.begin(), tiny.posXYZW.end(), 0);
        tiny.posXYZW[4] = 1e-6f;
        tiny.posXYZW[8] = 1;
        test(device, lib, tiny, 24, 1);
        // Exercises the tiled root histogram, scan and scatter with a partial tile.
        auto large = makeInit(32769);
        test(device, lib, large, 16, 24);
        std::fill(large.posXYZW.begin(), large.posXYZW.end(), 0);
        test(device, lib, large, 16, 24);
        // Uniform cloud, explicit invalid configurations and non-finite input.
        std::mt19937 rng(365);
        std::uniform_real_distribution<float> uniform(-1,1);
        for (auto& x : s.posXYZW) x = uniform(rng);
        test(device, lib, s, 12, 8);
        ForceConfig bad;
        bad.samples = 0;
        try { Renderer r(device, lib, 1, bad); assert(false); }
        catch (const std::invalid_argument&) {}
        Renderer r(device, lib, uint32_t(s.mass.size()));
        for (float value : {NAN, INFINITY}) {
            s.posXYZW[0] = value;
            try { r.uploadInitialData(s.posXYZW.data(), s.velXYZW.data(), s.mass.data()); assert(false); }
            catch (const std::invalid_argument&) {}
        }
        checkOrbit(device, lib);
        auditModulatedStep(device, lib);
        {
            const float pos[] = {1e12f,0,0,0};
            const float vel[] = {1e12f,0,0,0};
            const float mass[] = {1};
            Renderer limited(device, lib, 1);
            limited.uploadInitialData(pos, vel, mass);
            try { limited.step(1); assert(false); }
            catch (const std::runtime_error&) {}
            assert(limited.integrationRejected());
            assert(static_cast<const float*>(limited.positionBuffer().contents)[0] == pos[0]);
            limited.uploadInitialData(pos, vel, mass);
            assert(!limited.integrationRejected());
        }
        puts("GPU tiled, sampled, hybrid and native comparisons and tree invariants passed.");
    }
}
