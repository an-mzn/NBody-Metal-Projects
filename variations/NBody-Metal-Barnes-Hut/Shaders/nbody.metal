#include <metal_stdlib>
using namespace metal;

struct TreeNode {
    float4 cube;
    float4 massMoment;
    uint begin, end, child, escape;
};
constant uint noNode = 0xffffffffu;

float3 interaction(float3 d, float mass) {
    float inv = fast::rsqrt(dot(d, d) + 0.1f);
    return d * (mass * inv * inv * inv);
}

kernel void nbody_forces_tiled(const device float4* pos [[buffer(0)]],
                              const device float* mass [[buffer(1)]],
                              device float4* acc [[buffer(2)]],
                              constant uint& n [[buffer(3)]],
                              constant uint& sourceCount [[buffer(4)]],
                              const device uint* selected [[buffer(5)]],
                              uint gid [[thread_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint tile [[threads_per_threadgroup]]) {
    threadgroup float4 sources[256];
    float3 p = gid < n ? pos[gid].xyz : float3(0);
    float3 a = 0;
    for (uint base = 0; base < sourceCount; base += tile) {
        uint j = base + tid;
        if (j < sourceCount) {
            uint source = sourceCount == n ? j : selected[j];
            sources[tid] = float4(pos[source].xyz, mass[source]);
        }
        // Padded lanes help load the tile and participate in both barriers.
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint bound = min(tile, sourceCount-base);
        for (uint k = 0; k < bound; ++k)
            a += interaction(sources[k].xyz-p, sources[k].w);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (gid < n) acc[gid] = float4(a * (1e-4f * float(n)/float(sourceCount)), 0);
}

kernel void pack_sources(const device float4* pos [[buffer(0)]],
                         const device float* mass [[buffer(1)]],
                         const device uint* order [[buffer(2)]],
                         device float4* sources [[buffer(3)]],
                         constant uint& n [[buffer(4)]],
                         uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    uint id = order[i];
    sources[i] = float4(pos[id].xyz, mass[id]);
}

kernel void tree_forces(const device float4* sources [[buffer(0)]],
                        device float4* acc [[buffer(2)]],
                        constant uint& n [[buffer(3)]],
                        constant float& theta [[buffer(4)]],
                        const device TreeNode* nodes [[buffer(5)]],
                        const device uint* order [[buffer(6)]],
                        uint index [[thread_position_in_grid]]) {
    if (index >= n) return;
    // Consecutive lanes take spatial neighbours, but results stay in original particle order.
    uint gid = order[index];
    // An entirely coincident cloud has zero pair displacement for every target.
    if (nodes[0].cube.w == 0) {
        acc[gid] = 0;
        return;
    }
    float3 p = sources[index].xyz;
    float3 a = 0;
    for (uint i = 0; i != noNode;) {
        TreeNode node = nodes[i];
        float3 d = node.massMoment.xyz - p;
        float width = 2 * node.cube.w;
        bool outside = index < node.begin || index >= node.end;
        if (node.child == noNode) {
            for (uint j = node.begin; j < node.end; ++j) {
                if (j != index) a += interaction(sources[j].xyz-p, sources[j].w);
            }
        } else if (outside && width*width < theta*theta*dot(d,d)) {
            a += interaction(d, node.massMoment.w);
        } else {
            i = node.child;
            continue;
        }
        i = node.escape;
    }
    acc[gid] = float4(a * 1e-4f, 0);
}

float3 centralAttraction(float3 p, uint n) {
    float r2 = dot(p, p);
    float core = rsqrt(r2 + 0.65f * 0.65f);
    float halo = rsqrt(r2 + 2.0f * 2.0f);
    return -p * (float(n) * (0.12f * core*core*core + 0.18f * halo*halo*halo));
}

kernel void integrate(device float4* pos [[buffer(0)]],
                      device float4* vel [[buffer(1)]],
                      const device float4* acc [[buffer(2)]],
                      constant float& dt [[buffer(3)]],
                      constant uint& n [[buffer(4)]],
                      constant float& gravityScale [[buffer(5)]],
                      constant float& centralScale [[buffer(6)]],
                      device atomic_uint& failed [[buffer(7)]],
                      uint gid [[thread_position_in_grid]]) {
    if (gid >= n) return;
    float3 p = pos[gid].xyz;
    float3 a = acc[gid].xyz + centralScale * (1e-4f * centralAttraction(p, n));
    float3 v = vel[gid].xyz + (gravityScale * dt) * a;
    float3 next = p + v * dt;
    // Keep the last viable state if an extreme step would invalidate tree coordinates.
    const uint limit = as_type<uint>(1e12f);
    if (all((as_type<uint3>(next) & 0x7fffffffu) <= limit) &&
        all((as_type<uint3>(v) & 0x7fffffffu) <= limit)) {
        vel[gid] = float4(v, 0);
        pos[gid] = float4(next, 0);
    } else {
        atomic_store_explicit(&failed, 1, memory_order_relaxed);
    }
}

// Reduce bounds and initialise the permutation in the same pass. Chunk size is
// independent of SIMD width and must match the host dispatch.
struct Bounds { float4 lo, hi; };
kernel void tree_bounds(const device float4* pos [[buffer(0)]],
                        device Bounds* partial [[buffer(1)]],
                        device uint* order [[buffer(2)]],
                        constant uint& n [[buffer(3)]],
                        uint group [[threadgroup_position_in_grid]],
                        uint lane [[thread_index_in_threadgroup]],
                        uint width [[threads_per_threadgroup]]) {
    float3 lo = INFINITY, hi = -INFINITY;
    uint end = min(n, (group+1)*1024);
    for (uint i = group*1024+lane; i < end; i += width) {
        lo = min(lo, pos[i].xyz);
        hi = max(hi, pos[i].xyz);
        order[i] = i;
    }
    threadgroup float4 mins[128], maxs[128];
    mins[lane] = float4(lo, 0);
    maxs[lane] = float4(hi, 0);
    for (uint stride = width/2; stride; stride /= 2) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane < stride) {
            mins[lane] = min(mins[lane], mins[lane+stride]);
            maxs[lane] = max(maxs[lane], maxs[lane+stride]);
        }
    }
    if (lane == 0) partial[group] = {mins[0], maxs[0]};
}

struct Frontier {
    atomic_uint allocated;
    uint begin, end;
};

kernel void tree_root(const device Bounds* partial [[buffer(0)]],
                      device TreeNode* nodes [[buffer(1)]],
                      device Frontier& frontier [[buffer(2)]],
                      device uint* indirect [[buffer(3)]],
                      constant uint& n [[buffer(4)]],
                      uint lane [[thread_index_in_threadgroup]],
                      uint width [[threads_per_threadgroup]]) {
    float4 lo = INFINITY, hi = -INFINITY;
    for (uint i = lane; i < (n+1023)/1024; i += width) {
        lo = min(lo, partial[i].lo);
        hi = max(hi, partial[i].hi);
    }
    threadgroup float4 mins[128], maxs[128];
    mins[lane] = lo;
    maxs[lane] = hi;
    for (uint stride = width/2; stride; stride /= 2) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane < stride) {
            mins[lane] = min(mins[lane], mins[lane+stride]);
            maxs[lane] = max(maxs[lane], maxs[lane+stride]);
        }
    }
    if (lane == 0) {
        float3 radius = (maxs[0].xyz-mins[0].xyz)*0.5f;
        float halfWidth = max(radius.x, max(radius.y, radius.z))*1.000001f;
        nodes[0] = {float4((maxs[0].xyz+mins[0].xyz)*0.5f, halfWidth),
                    float4(0), 0, n, noNode, noNode};
        atomic_store_explicit(&frontier.allocated, 1, memory_order_relaxed);
        frontier.begin = 0;
        frontier.end = 1;
        indirect[0] = indirect[1] = indirect[2] = 1;
    }
}

uint octant(float3 p, float3 centre) {
    return uint(p.x >= centre.x) | (uint(p.y >= centre.y) << 1) | (uint(p.z >= centre.z) << 2);
}

struct BuildConfig { uint leaf, depth, limit, capacity; };

kernel void tree_split(const device float4* pos [[buffer(0)]],
                       const device float* mass [[buffer(1)]],
                       device TreeNode* nodes [[buffer(2)]],
                       device uint* order [[buffer(3)]],
                       device uint* scratch [[buffer(4)]],
                       device Frontier& frontier [[buffer(5)]],
                       constant BuildConfig& cfg [[buffer(6)]],
                       uint group [[threadgroup_position_in_grid]],
                       uint lane [[thread_index_in_threadgroup]],
                       uint width [[threads_per_threadgroup]],
                       uint wave [[simdgroup_index_in_threadgroup]],
                       uint waveLane [[thread_index_in_simdgroup]],
                       uint waves [[simdgroups_per_threadgroup]]) {
    uint index = frontier.begin + group;
    if (index >= frontier.end) return;
    TreeNode node = nodes[index];
    bool split = node.end-node.begin > cfg.leaf && cfg.depth < cfg.limit && node.cube.w > 0;
    threadgroup atomic_uint bins[8];
    threadgroup float4 partial[64];
    threadgroup atomic_uint childBase;
    if (lane < 8) atomic_store_explicit(&bins[lane], 0, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float4 sum = 0;
    for (uint i = node.begin+lane; i < node.end; i += width) {
        uint id = order[i];
        float3 p = pos[id].xyz;
        float m = mass[id];
        sum += float4(m*p, m);
        if (split) atomic_fetch_add_explicit(&bins[octant(p, node.cube.xyz)], 1, memory_order_relaxed);
    }
    sum = simd_sum(sum);
    if (waveLane == 0) partial[wave] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane == 0) {
        for (uint w = 1; w < waves; ++w) sum += partial[w];
        node.massMoment = float4(sum.xyz/sum.w, sum.w);
        uint base = noNode;
        if (split) {
            uint count[8], required = 0;
            for (uint b = 0; b < 8; ++b) {
                count[b] = atomic_load_explicit(&bins[b], memory_order_relaxed);
                required += count[b] != 0;
            }
            uint candidate = atomic_load_explicit(&frontier.allocated, memory_order_relaxed);
            // A failed reservation leaves an exact leaf, with no holes in the frontier.
            while (candidate + required <= cfg.capacity) {
                if (atomic_compare_exchange_weak_explicit(&frontier.allocated, &candidate,
                    candidate+required, memory_order_relaxed, memory_order_relaxed)) {
                    base = candidate;
                    break;
                }
            }
            if (base != noNode) {
                uint cursor = node.begin, child = base;
                float radius = node.cube.w*0.5f;
                for (uint b = 0; b < 8; ++b) {
                    atomic_store_explicit(&bins[b], cursor, memory_order_relaxed);
                    if (!count[b]) continue;
                    float3 direction = float3(b&1u ? 1 : -1, b&2u ? 1 : -1, b&4u ? 1 : -1);
                    uint end = cursor + count[b];
                    uint escape = end == node.end ? node.escape : child+1;
                    nodes[child++] = {float4(node.cube.xyz+direction*radius, radius),
                                      float4(0), cursor, end, noNode, escape};
                    cursor = end;
                }
            }
        }
        // Other lanes continue to use the original cube and range during scatter.
        nodes[index].massMoment = node.massMoment;
        nodes[index].child = base;
        atomic_store_explicit(&childBase, base, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (atomic_load_explicit(&childBase, memory_order_relaxed) == noNode) return;
    for (uint i = node.begin+lane; i < node.end; i += width) {
        uint id = order[i];
        uint b = octant(pos[id].xyz, node.cube.xyz);
        uint slot = atomic_fetch_add_explicit(&bins[b], 1, memory_order_relaxed);
        scratch[slot] = id;
    }
    // All reads of order and writes of scratch for this disjoint range finish
    // before any lane replaces order. The host orders levels at encoder boundaries.
    threadgroup_barrier(mem_flags::mem_device);
    for (uint i = node.begin+lane; i < node.end; i += width) order[i] = scratch[i];
}

kernel void tree_advance(device Frontier& frontier [[buffer(0)]],
                         device uint* indirect [[buffer(1)]]) {
    frontier.begin = frontier.end;
    frontier.end = atomic_load_explicit(&frontier.allocated, memory_order_relaxed);
    // Empty levels dispatch one guarded group for portability.
    indirect[0] = max(1u, frontier.end-frontier.begin);
}

// Above the large-root threshold, partition the first level across many
// groups. One group walking the entire root otherwise serializes construction.
struct RootTile { uint offsets[8]; float4 moment; };

kernel void root_histogram(const device float4* pos [[buffer(0)]],
                           const device float* mass [[buffer(1)]],
                           const device TreeNode* nodes [[buffer(2)]],
                           device RootTile* tiles [[buffer(3)]],
                           constant uint& n [[buffer(4)]],
                           uint group [[threadgroup_position_in_grid]],
                           uint lane [[thread_index_in_threadgroup]],
                           uint width [[threads_per_threadgroup]],
                           uint wave [[simdgroup_index_in_threadgroup]],
                           uint waveLane [[thread_index_in_simdgroup]],
                           uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup atomic_uint bins[8];
    threadgroup float4 sums[128];
    if (lane < 8) atomic_store_explicit(&bins[lane], 0, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float4 sum = 0;
    float3 centre = nodes[0].cube.xyz;
    for (uint i = group*1024+lane; i < min(n, (group+1)*1024); i += width) {
        float3 p = pos[i].xyz;
        float m = mass[i];
        sum += float4(p*m, m);
        atomic_fetch_add_explicit(&bins[octant(p, centre)], 1, memory_order_relaxed);
    }
    sum = simd_sum(sum);
    if (waveLane == 0) sums[wave] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane < 8) tiles[group].offsets[lane] = atomic_load_explicit(&bins[lane], memory_order_relaxed);
    if (lane == 0) {
        for (uint w = 1; w < waves; ++w) sum += sums[w];
        tiles[group].moment = sum;
    }
}

kernel void root_prefix(device TreeNode* nodes [[buffer(0)]],
                        device Frontier& frontier [[buffer(1)]],
                        device uint* indirect [[buffer(2)]],
                        device RootTile* tiles [[buffer(3)]],
                        constant uint& n [[buffer(4)]],
                        uint lane [[thread_index_in_threadgroup]],
                        uint width [[threads_per_threadgroup]]) {
    const uint tileCount = (n+1023)/1024;
    threadgroup uint counts[8];
    threadgroup float4 sums[128];
    float4 sum = 0;
    for (uint i = lane; i < tileCount; i += width) sum += tiles[i].moment;
    sums[lane] = sum;
    if (lane < 8) {
        uint count = 0;
        for (uint i = 0; i < tileCount; ++i) count += tiles[i].offsets[lane];
        counts[lane] = count;
    }
    for (uint stride = width/2; stride; stride /= 2) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane < stride) sums[lane] += sums[lane+stride];
    }
    if (lane >= 8) return;
    float4 cube = nodes[0].cube;
    if (lane == 0) {
        uint end = 1;
        if (cube.w > 0) {
            uint cursor = 0;
            for (uint b = 0; b < 8; ++b) {
                if (!counts[b]) continue;
                uint next = cursor + counts[b];
                float3 direction = float3(b&1u ? 1 : -1, b&2u ? 1 : -1, b&4u ? 1 : -1);
                float radius = cube.w*0.5f;
                nodes[end] = {float4(cube.xyz+direction*radius, radius), float4(0),
                              cursor, next, noNode, next == n ? noNode : end+1};
                cursor = next;
                ++end;
            }
        }
        nodes[0].child = end > 1 ? 1 : noNode;
        nodes[0].massMoment = float4(sums[0].xyz/sums[0].w, sums[0].w);
        atomic_store_explicit(&frontier.allocated, end, memory_order_relaxed);
        frontier.begin = 1;
        frontier.end = end;
        indirect[0] = max(1u, end-1);
    }
    if (cube.w == 0) return;
    uint start = 0;
    for (uint b = 0; b < lane; ++b) start += counts[b];
    for (uint i = 0; i < tileCount; ++i) {
        uint count = tiles[i].offsets[lane];
        tiles[i].offsets[lane] = start;
        start += count;
    }
}

kernel void root_scatter(const device float4* pos [[buffer(0)]],
                         const device TreeNode* nodes [[buffer(1)]],
                         const device RootTile* tiles [[buffer(2)]],
                         device uint* order [[buffer(3)]],
                         constant uint& n [[buffer(4)]],
                         uint group [[threadgroup_position_in_grid]],
                         uint lane [[thread_index_in_threadgroup]],
                         uint width [[threads_per_threadgroup]]) {
    if (nodes[0].child == noNode) return;
    threadgroup atomic_uint offsets[8];
    if (lane < 8) atomic_store_explicit(&offsets[lane], tiles[group].offsets[lane], memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint i = group*1024+lane; i < min(n, (group+1)*1024); i += width) {
        uint bin = octant(pos[i].xyz, nodes[0].cube.xyz);
        uint slot = atomic_fetch_add_explicit(&offsets[bin], 1, memory_order_relaxed);
        order[slot] = i;
    }
}
