#include "Octree.hpp"
#include <algorithm>
#include <limits>

bool validParticle(const float* p, float m) {
    return std::isfinite(m) && m >= std::numeric_limits<float>::min() && m <= 1e12f &&
        std::abs(p[0]) <= 1e12f && std::abs(p[1]) <= 1e12f && std::abs(p[2]) <= 1e12f;
}

static void addForce(Acceleration& a, const float* p, const float* q, double mass) {
    double x = double(q[0]) - p[0], y = double(q[1]) - p[1], z = double(q[2]) - p[2];
    double r2 = x*x + y*y + z*z + 0.1;
    double s = 1e-4 * mass / (r2 * std::sqrt(r2));
    a[0] += x*s;
    a[1] += y*s;
    a[2] += z*s;
}

Acceleration directForce(const float* p, const float* m, uint32_t n, uint32_t target) {
    Acceleration a{};
    if (!validParticle(p + 4*target, m[target])) return a;
    for (uint32_t j = 0; j < n; ++j)
        if (j != target && validParticle(p + 4*j, m[j]))
            addForce(a, p + 4*target, p + 4*j, m[j]);
    return a;
}

void Octree::build(const float* p, const float* m, uint32_t n, ForceConfig config) {
    if (!config.valid()) throw std::invalid_argument("Invalid force configuration");
    nodes.clear();
    order.clear();
    rank.assign(n, noNode);
    if (!n) return;
    float lo[3] = {INFINITY, INFINITY, INFINITY}, hi[3] = {-INFINITY, -INFINITY, -INFINITY};
    for (uint32_t i = 0; i < n; ++i) {
        if (!validParticle(p + 4*i, m[i])) continue;
        order.push_back(i);
        for (int k = 0; k < 3; ++k) {
            lo[k] = std::min(lo[k], p[4*i+k]);
            hi[k] = std::max(hi[k], p[4*i+k]);
        }
    }
    if (order.empty()) return;
    scratch.resize(order.size());
    TreeNode root{};
    root.escape = root.child = noNode;
    root.end = uint32_t(order.size());
    for (int k = 0; k < 3; ++k) {
        root.cube[k] = (lo[k] + hi[k]) * 0.5f;
        root.cube[3] = std::max(root.cube[3], (hi[k] - lo[k]) * 0.5f);
    }
    root.cube[3] *= 1.000001f;
    nodes.push_back(root);
    split(0, 0, p, m, config);
    for (uint32_t i = 0; i < order.size(); ++i) rank[order[i]] = i;
}

static unsigned octant(const float* p, const float* centre) {
    return unsigned(p[0] >= centre[0]) | (unsigned(p[1] >= centre[1]) << 1) |
           (unsigned(p[2] >= centre[2]) << 2);
}

void Octree::split(uint32_t index, uint32_t depth, const float* p, const float* m,
                   ForceConfig config) {
    TreeNode node = nodes[index];
    uint32_t count[8]{}, offsets[8]{};
    double weighted[3]{}, total = 0;
    for (uint32_t i = node.begin; i < node.end; ++i) {
        uint32_t id = order[i];
        const float* q = p + 4*id;
        ++count[octant(q, node.cube)];
        total += m[id];
        for (int k = 0; k < 3; ++k) weighted[k] += double(m[id])*q[k];
    }
    node.massMoment[3] = float(total);
    for (int k = 0; k < 3; ++k) node.massMoment[k] = float(weighted[k]/total);
    if (node.end - node.begin <= config.leaf || depth == config.depth || node.cube[3] == 0 ||
        nodes.size() + 8 > 2*order.size()) {
        nodes[index] = node;
        return;
    }
    node.child = uint32_t(nodes.size());
    uint32_t cursor = node.begin;
    for (unsigned b = 0; b < 8; ++b) {
        offsets[b] = cursor;
        if (!count[b]) continue;
        TreeNode child{};
        child.cube[3] = node.cube[3]*0.5f;
        for (int k = 0; k < 3; ++k)
            child.cube[k] = node.cube[k] + ((b & (1u << k)) ? child.cube[3] : -child.cube[3]);
        child.begin = cursor;
        cursor += count[b];
        child.end = cursor;
        child.child = noNode;
        child.escape = cursor == node.end ? node.escape : uint32_t(nodes.size()+1);
        nodes.push_back(child);
    }
    const uint32_t endChildren = uint32_t(nodes.size());
    nodes[index] = node;
    for (uint32_t i = node.begin; i < node.end; ++i) {
        uint32_t id = order[i];
        scratch[offsets[octant(p + 4*id, node.cube)]++] = id;
    }
    std::copy(scratch.begin()+node.begin, scratch.begin()+node.end, order.begin()+node.begin);
    for (uint32_t child = node.child; child < endChildren; ++child)
        split(child, depth+1, p, m, config);
}

Acceleration Octree::force(const float* p, const float* m, uint32_t target, float theta) const {
    Acceleration a{};
    if (rank[target] == noNode || nodes[0].cube[3] == 0) return a;
    const float* q = p + 4*target;
    for (uint32_t i = 0; i != noNode;) {
        const auto& node = nodes[i];
        if (node.child == noNode) {
            for (uint32_t j = node.begin; j < node.end; ++j)
                if (order[j] != target) addForce(a, q, p + 4*order[j], m[order[j]]);
            i = node.escape;
            continue;
        }
        double x = double(node.massMoment[0]) - q[0], y = double(node.massMoment[1]) - q[1];
        double z = double(node.massMoment[2]) - q[2], width = 2.0*node.cube[3];
        if ((rank[target] < node.begin || rank[target] >= node.end) &&
            width*width < double(theta)*theta*(x*x + y*y + z*z)) {
            addForce(a, q, node.massMoment, node.massMoment[3]);
            i = node.escape;
        } else i = node.child;
    }
    return a;
}
