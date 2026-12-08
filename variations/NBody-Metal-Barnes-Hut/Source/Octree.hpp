#pragma once
#include "ForceConfig.hpp"
#include <array>
#include <vector>

constexpr uint32_t noNode = UINT32_MAX;
// Matches TreeNode in Metal. massMoment.xyz is the centre of mass.
struct alignas(16) TreeNode {
    float cube[4];
    float massMoment[4];
    uint32_t begin, end, child, escape;
};
static_assert(sizeof(TreeNode) == 48);

using Acceleration = std::array<double, 3>;
bool validParticle(const float* p, float m);
Acceleration directForce(const float* p, const float* m, uint32_t n, uint32_t target);
class Octree {
public:
    void build(const float* p, const float* m, uint32_t n, ForceConfig config);
    Acceleration force(const float* p, const float* m, uint32_t target, float theta) const;
    std::vector<TreeNode> nodes;
    size_t scratchBytes() const { return scratch.capacity()*sizeof(uint32_t); }

    std::vector<uint32_t> order, rank;
private:
    std::vector<uint32_t> scratch;
    void split(uint32_t index, uint32_t depth, const float* p, const float* m,
               ForceConfig config);
};
