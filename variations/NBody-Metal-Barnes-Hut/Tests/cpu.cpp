#include "../Source/Octree.hpp"
#include "../Source/Sim.hpp"
#include <algorithm>
#include <cassert>
#include <cstdio>
#include <functional>

static void check(const SimInit& s, ForceConfig c) {
    Octree tree;
    const uint32_t n = uint32_t(s.mass.size());
    tree.build(s.posXYZW.data(), s.mass.data(), n, c);
    std::vector<bool> seen(n), visited(tree.nodes.size());
    std::function<void(uint32_t, uint32_t)> visit = [&](uint32_t index, uint32_t depth) {
        assert(index < tree.nodes.size() && depth <= c.depth && !visited[index]);
        visited[index] = true;
        const auto& node = tree.nodes[index];
        assert(node.begin < node.end && node.end <= tree.order.size());
        double total = 0, weighted[3]{};
        for (uint32_t i = node.begin; i < node.end; ++i) {
            uint32_t id = tree.order[i];
            assert(id < n && tree.rank[id] == i);
            total += s.mass[id];
            for (unsigned k = 0; k < 3; ++k) {
                float x = s.posXYZW[4*id+k];
                assert(std::abs(x-node.cube[k]) <= node.cube[3] + 2e-6f);
                weighted[k] += double(x)*s.mass[id];
            }
            if (node.child == noNode) {
                assert(!seen[id]);
                seen[id] = true;
            }
        }
        assert(std::abs(total-node.massMoment[3]) <= 1e-6*total);
        for (unsigned k = 0; k < 3; ++k)
            assert(std::abs(weighted[k]/total-node.massMoment[k]) < 1e-6);
        if (node.child == noNode) return;
        uint32_t cursor = node.begin;
        for (uint32_t i = node.child; i != node.escape; i = tree.nodes[i].escape) {
            visit(i, depth+1);
            assert(tree.nodes[i].begin == cursor);
            cursor = tree.nodes[i].end;
        }
        assert(cursor == node.end);
    };
    if (!tree.nodes.empty()) visit(0, 0);
    assert(std::all_of(visited.begin(), visited.end(), [](bool b){ return b; }));
    double errors[4]{};
    const float theta[] = {0, .25f, .5f, 1.f};
    for (uint32_t i = 0; i < n; ++i) {
        assert(seen[i] == validParticle(s.posXYZW.data()+4*i, s.mass[i]));
        auto ref = directForce(s.posXYZW.data(), s.mass.data(), n, i);
        for (unsigned t = 0; t < 4; ++t) {
            auto a = tree.force(s.posXYZW.data(), s.mass.data(), i, theta[t]);
            for (unsigned k = 0; k < 3; ++k) {
                double e = std::abs(a[k]-ref[k]);
                if (!t) assert(e < 1e-10);
                errors[t] += e*e;
            }
        }
    }
    assert(errors[1] <= errors[3]+1e-18);
}

int main() {
    ForceConfig c;
    c.leaf = 4;
    for (uint32_t n : {0u, 1u, 2u, 259u, 1021u}) {
        for (uint32_t shape = 0; shape < startingShapeCount; ++shape) {
            auto s = makeInit(n, 42, StartingShape(shape));
            for (uint32_t i = 0; i < n; ++i) s.mass[i] = 0.25f + i%11;
            check(s, c);
        }
    }
    auto s = makeInit(271);
    std::mt19937 rng(42);
    std::uniform_real_distribution<float> value(-1, 1);
    for (auto& x : s.posXYZW) x = value(rng);
    check(s, c);
    for (auto& x : s.posXYZW) x *= 1e-5f;
    s.posXYZW[0] = 1;
    c.depth = 24;
    check(s, c);
    std::fill(s.posXYZW.begin(), s.posXYZW.end(), 0);
    s.posXYZW[4] = 1;
    s.posXYZW[8] = -1;
    check(s, c);
    s.posXYZW[4] = -1;
    s.posXYZW[8] = 1;
    s.posXYZW[12] = NAN;
    s.posXYZW[16] = INFINITY;
    s.mass[5] = INFINITY;
    check(s, c);
    c.depth = 0;
    check(s, c);
    c.theta = NAN;
    assert(!c.valid());
    c.theta = .5f;
    c.depth = 25;
    assert(!c.valid());
    puts("CPU octree invariants and direct-force comparisons passed.");
}
