#import <Foundation/Foundation.h>
#import "Renderer.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>

using Clock = std::chrono::steady_clock;
static double elapsed(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now()-start).count();
}
static bool finished(id<MTLCommandBuffer> cb) {
    return !cb || cb.status >= MTLCommandBufferStatusCompleted;
}
static void check(id<MTLCommandBuffer> cb) {
    if (cb.status == MTLCommandBufferStatusError) {
        NSLog(@"Simulation command failed: %@", cb.error);
        std::abort();
    }
}
static double gpuTime(id<MTLCommandBuffer> cb) {
    return cb ? (cb.GPUEndTime-cb.GPUStartTime)*1000 : 0;
}
struct Renderer::Diagnostics {
    std::mutex lock;
    StepTiming latest;
    bool ready = false;
};

struct Renderer::CompletionState {
    // Each asynchronous command owns one flag until its CPU callback has read
    // it. Synchronous calls use a third flag on the single submitting thread.
    std::array<std::atomic_bool, 2> busy{{false, false}};
    std::atomic_bool rejected{false};
};

Renderer::Renderer(id<MTLDevice> device, NSURL* url, uint32_t n, ForceConfig config)
    : device_(device), n_(n), config_(config) {
    if (!device || !n || n > 1000000 || !config.valid())
        throw std::invalid_argument("Invalid Metal device, particle count or force configuration");
    completion_ = std::make_shared<CompletionState>();
    for (auto& flag : integrationFaults_) flag = allocate(sizeof(uint32_t));
    if (config_.diagnostics) diagnostics_ = std::make_shared<Diagnostics>();
    NSError* error = nil;
    library_ = [device_ newLibraryWithURL:url error:&error];
    if (!library_) {
        NSLog(@"Could not load %@: %@", url, error);
        std::abort();
    }
    tiled_ = pipeline(@"nbody_forces_tiled");
    integrate_ = pipeline(@"integrate");
    queue_ = [device_ newCommandQueue];
    pos_ = allocate(16*n);
    vel_ = allocate(16*n);
    mass_ = allocate(4*n);
    acc_ = allocate(16*n);
    if (config.mode == ForceMode::Sampled && config.samples < n) {
        // The legacy hash depends only on the count and budget. Reuse its
        // source IDs across threadgroups and steps, while gathering live positions.
        sampledIDs_ = allocate(sizeof(uint32_t)*config.samples);
        auto* ids = static_cast<uint32_t*>(sampledIDs_.contents);
        for (uint32_t j = 0; j < config.samples; ++j) {
            uint32_t begin = uint64_t(j)*n/config.samples;
            uint32_t end = uint64_t(j+1)*n/config.samples;
            uint32_t hash = j*747796405u + 2891336453u;
            hash = ((hash >> ((hash >> 28u)+4u)) ^ hash)*277803737u;
            hash = (hash >> 22u) ^ hash;
            ids[j] = begin + hash%(end-begin);
        }
    }
    if (config.mode == ForceMode::Hybrid || config.mode == ForceMode::Native) {
        treeForce_ = pipeline(@"tree_forces");
        pack_ = pipeline(@"pack_sources");
        packed_ = allocate(16*n, MTLResourceStorageModePrivate);
        // Budget native scratch from the leaf size. A pathological tree can
        // run out of nodes and will then evaluate the affected leaves exactly.
        nodeCapacity_ = config.mode == ForceMode::Native
            ? std::min(2*n, std::max(64u, 8*n/(config.leaf+1) + 256u))
            : std::min(2*n, 256u);
        nodes_ = allocate(nodeCapacity_*sizeof(TreeNode));
        order_ = allocate(4*n);
    }
    if (config.mode == ForceMode::Native) {
        bounds_ = pipeline(@"tree_bounds");
        root_ = pipeline(@"tree_root");
        split_ = pipeline(@"tree_split");
        advance_ = pipeline(@"tree_advance");
        partial_ = allocate(32*((n+1023)/1024), MTLResourceStorageModePrivate);
        frontier_ = allocate(12, MTLResourceStorageModePrivate);
        indirect_ = allocate(16, MTLResourceStorageModePrivate);
        scratch_ = allocate(4*n, MTLResourceStorageModePrivate);
        if (parallelRoot()) {
            rootHistogram_ = pipeline(@"root_histogram");
            rootPrefix_ = pipeline(@"root_prefix");
            rootScatter_ = pipeline(@"root_scatter");
            rootTiles_ = allocate(48*((n+1023)/1024), MTLResourceStorageModePrivate);
        }
    }
}

id<MTLComputePipelineState> Renderer::pipeline(NSString* name) {
    id<MTLFunction> function = [library_ newFunctionWithName:name];
    NSError* error = nil;
    id<MTLComputePipelineState> state = function ?
        [device_ newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!state) {
        NSLog(@"Could not load pipeline %@: %@", name, error);
        std::abort();
    }
    return state;
}

id<MTLBuffer> Renderer::allocate(NSUInteger bytes, MTLResourceOptions storage) {
    id<MTLBuffer> buffer = [device_ newBufferWithLength:bytes options:storage];
    if (!buffer) throw std::runtime_error("Metal buffer allocation failed");
    allocated_ += bytes;
    return buffer;
}

uint64_t Renderer::allocatedBytes() const {
    return allocated_ + tree_.nodes.capacity()*sizeof(TreeNode)
        + (tree_.order.capacity()+tree_.rank.capacity())*sizeof(uint32_t)
        + tree_.scratchBytes();
}

bool Renderer::completedTiming(StepTiming& result) const {
    if (!diagnostics_) return false;
    std::lock_guard lock(diagnostics_->lock);
    result = diagnostics_->latest;
    return diagnostics_->ready;
}

bool Renderer::integrationRejected() const {
    return completion_->rejected.load();
}

void Renderer::uploadInitialData(const float* pos, const float* vel, const float* mass) {
    for (uint32_t i = 0; i < n_; ++i)
        if (!validParticle(pos+4*i, mass[i]) || !validParticle(vel+4*i, 1))
            throw std::invalid_argument("Non-finite or out-of-range particle state");
    if (lastStep_) [lastStep_ waitUntilCompleted];
    completion_->rejected.store(false);
    // Queue the upload with rendering as well as compute, including on restart.
    id<MTLBuffer> stPos = [device_ newBufferWithBytes:pos length:16*n_ options:MTLResourceStorageModeShared];
    id<MTLBuffer> stVel = [device_ newBufferWithBytes:vel length:16*n_ options:MTLResourceStorageModeShared];
    id<MTLBuffer> stMass = [device_ newBufferWithBytes:mass length:4*n_ options:MTLResourceStorageModeShared];
    if (!stPos || !stVel || !stMass) throw std::runtime_error("Metal staging allocation failed");
    id<MTLCommandBuffer> cb = [queue_ commandBuffer];
    id<MTLBlitCommandEncoder> enc = [cb blitCommandEncoder];
    [enc copyFromBuffer:stPos sourceOffset:0 toBuffer:pos_ destinationOffset:0 size:16*n_];
    [enc copyFromBuffer:stVel sourceOffset:0 toBuffer:vel_ destinationOffset:0 size:16*n_];
    [enc copyFromBuffer:stMass sourceOffset:0 toBuffer:mass_ destinationOffset:0 size:4*n_];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    check(cb);
}

static void dispatch1D(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> ps, uint32_t n) {
    NSUInteger tg = std::min({NSUInteger(256), ps.threadExecutionWidth*8, ps.maxTotalThreadsPerThreadgroup});
    [enc dispatchThreadgroups:MTLSizeMake((n+tg-1)/tg, 1, 1)
       threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
}

void Renderer::encodeTree(id<MTLCommandBuffer> cb) {
    {
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:bounds_];
        [enc setBuffer:pos_ offset:0 atIndex:0];
        [enc setBuffer:partial_ offset:0 atIndex:1];
        [enc setBuffer:order_ offset:0 atIndex:2];
        [enc setBytes:&n_ length:4 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake((n_+1023)/1024, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
        [enc setComputePipelineState:root_];
        [enc setBuffer:partial_ offset:0 atIndex:0];
        [enc setBuffer:nodes_ offset:0 atIndex:1];
        [enc setBuffer:frontier_ offset:0 atIndex:2];
        [enc setBuffer:indirect_ offset:0 atIndex:3];
        [enc setBytes:&n_ length:4 atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        [enc endEncoding];
    }
    if (parallelRoot()) {
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        MTLSize tiles = MTLSizeMake((n_+1023)/1024, 1, 1), group = MTLSizeMake(128, 1, 1);
        [enc setComputePipelineState:rootHistogram_];
        [enc setBuffer:pos_ offset:0 atIndex:0];
        [enc setBuffer:mass_ offset:0 atIndex:1];
        [enc setBuffer:nodes_ offset:0 atIndex:2];
        [enc setBuffer:rootTiles_ offset:0 atIndex:3];
        [enc setBytes:&n_ length:4 atIndex:4];
        [enc dispatchThreadgroups:tiles threadsPerThreadgroup:group];

        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
        [enc setComputePipelineState:rootPrefix_];
        [enc setBuffer:nodes_ offset:0 atIndex:0];
        [enc setBuffer:frontier_ offset:0 atIndex:1];
        [enc setBuffer:indirect_ offset:0 atIndex:2];
        [enc setBuffer:rootTiles_ offset:0 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:group];

        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
        [enc setComputePipelineState:rootScatter_];
        [enc setBuffer:pos_ offset:0 atIndex:0];
        [enc setBuffer:nodes_ offset:0 atIndex:1];
        [enc setBuffer:rootTiles_ offset:0 atIndex:2];
        [enc setBuffer:order_ offset:0 atIndex:3];
        [enc dispatchThreadgroups:tiles threadsPerThreadgroup:group];
        [enc endEncoding];
    }
    for (uint32_t depth = parallelRoot() ? 1 : 0; depth <= config_.depth; ++depth) {
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:split_];
        [enc setBuffer:pos_ offset:0 atIndex:0];
        [enc setBuffer:mass_ offset:0 atIndex:1];
        [enc setBuffer:nodes_ offset:0 atIndex:2];
        [enc setBuffer:order_ offset:0 atIndex:3];
        [enc setBuffer:scratch_ offset:0 atIndex:4];
        [enc setBuffer:frontier_ offset:0 atIndex:5];
        const uint32_t params[] = {config_.leaf, depth, config_.depth, nodeCapacity_};
        [enc setBytes:params length:sizeof(params) atIndex:6];
        [enc dispatchThreadgroupsWithIndirectBuffer:indirect_ indirectBufferOffset:0
            threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        if (depth < config_.depth) {
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
            [enc setComputePipelineState:advance_];
            [enc setBuffer:frontier_ offset:0 atIndex:0];
            [enc setBuffer:indirect_ offset:0 atIndex:1];
            [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        }
        [enc endEncoding];
    }
}

double Renderer::step(float dt, bool wait, float gravity, float central, StepTiming* timing) {
    if (!std::isfinite(dt) || dt < 0 || dt > 1 ||
        !std::isfinite(gravity) || std::abs(gravity) > 100 ||
        !std::isfinite(central) || std::abs(central) > 100)
        throw std::invalid_argument("Invalid timestep or gravity scale");
    if (config_.controlled) { gravity = 1; central = 0; }
    auto start = Clock::now();
    StepTiming result;
    const bool hybrid = config_.mode == ForceMode::Hybrid;
    const bool native = config_.mode == ForceMode::Native;
    if (hybrid && !finished(lastStep_)) {
        if (!wait) return -1;
        [lastStep_ waitUntilCompleted];
        check(lastStep_);
    }
    uint32_t slot = 2;
    if (!wait) {
        for (slot = 0; slot < completion_->busy.size(); ++slot)
            if (!completion_->busy[slot].exchange(true)) break;
        if (slot == completion_->busy.size()) return -1;
    }
    id<MTLBuffer> faults = integrationFaults_[slot];
    auto* flags = static_cast<uint32_t*>(faults.contents);
    *flags = 0;
    if (hybrid) {
        auto buildStart = Clock::now();
        tree_.build(static_cast<const float*>(pos_.contents),
                    static_cast<const float*>(mass_.contents), n_, config_);
        if (tree_.nodes.size() > nodeCapacity_) {
            allocated_ -= nodes_.length;
            nodeCapacity_ = std::min(2*n_, 2*uint32_t(tree_.nodes.size()));
            nodes_ = allocate(nodeCapacity_*sizeof(TreeNode));
        }
        memcpy(nodes_.contents, tree_.nodes.data(), tree_.nodes.size()*sizeof(TreeNode));
        memcpy(order_.contents, tree_.order.data(), 4*n_);
        result.cpuTree = elapsed(buildStart);
    }
    auto encodeStart = Clock::now();
    const bool profile = timing || (diagnostics_ && stepsEncoded_++ % 30 == 0);
    id<MTLCommandBuffer> force = [queue_ commandBuffer];
    id<MTLCommandBuffer> build = native ? (profile ? [queue_ commandBuffer] : force) : nil;
    if (native) encodeTree(build);
    {
        id<MTLComputeCommandEncoder> enc = [force computeCommandEncoder];
        if (hybrid || native) {
            [enc setComputePipelineState:pack_];
            [enc setBuffer:pos_ offset:0 atIndex:0];
            [enc setBuffer:mass_ offset:0 atIndex:1];
            [enc setBuffer:order_ offset:0 atIndex:2];
            [enc setBuffer:packed_ offset:0 atIndex:3];
            [enc setBytes:&n_ length:4 atIndex:4];
            dispatch1D(enc, pack_, n_);
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
        }
        auto state = (hybrid || native) ? treeForce_ : tiled_;
        [enc setComputePipelineState:state];
        [enc setBuffer:(hybrid || native ? packed_ : pos_) offset:0 atIndex:0];
        [enc setBuffer:mass_ offset:0 atIndex:1];
        [enc setBuffer:acc_ offset:0 atIndex:2];
        [enc setBytes:&n_ length:4 atIndex:3];
        if (hybrid || native) {
            [enc setBytes:&config_.theta length:4 atIndex:4];
            [enc setBuffer:nodes_ offset:0 atIndex:5];
            [enc setBuffer:order_ offset:0 atIndex:6];
        } else {
            uint32_t sources = config_.mode == ForceMode::Direct ? n_ : std::min(n_, config_.samples);
            [enc setBytes:&sources length:4 atIndex:4];
            // Bind a valid dummy resource for the exact branch, which never reads it.
            [enc setBuffer:(sampledIDs_ ?: mass_) offset:0 atIndex:5];
        }
        dispatch1D(enc, state, n_);
        [enc endEncoding];
    }
    id<MTLCommandBuffer> integration = profile && dt > 0 ? [queue_ commandBuffer] : force;
    if (dt > 0) {
        id<MTLComputeCommandEncoder> enc = [integration computeCommandEncoder];
        [enc setComputePipelineState:integrate_];
        [enc setBuffer:pos_ offset:0 atIndex:0];
        [enc setBuffer:vel_ offset:0 atIndex:1];
        [enc setBuffer:acc_ offset:0 atIndex:2];
        [enc setBytes:&dt length:4 atIndex:3];
        [enc setBytes:&n_ length:4 atIndex:4];
        [enc setBytes:&gravity length:4 atIndex:5];
        [enc setBytes:&central length:4 atIndex:6];
        [enc setBuffer:faults offset:0 atIndex:7];
        dispatch1D(enc, integrate_, n_);
        [enc endEncoding];
    }
    result.encode = elapsed(encodeStart);
    auto stats = diagnostics_;
    auto completionState = completion_;
    // Metal retains all bound buffers. Capture the diagnostic state independently of Renderer lifetime.
    id<MTLCommandBuffer> treeTiming = build != force ? build : nil;
    id<MTLCommandBuffer> forceTiming = integration != force ? force : nil;
    [integration addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        check(completed);
        if (forceTiming) check(forceTiming);
        if (treeTiming) check(treeTiming);
        const auto* flags = static_cast<const uint32_t*>(faults.contents);
        if (*flags && !completionState->rejected.exchange(true))
            NSLog(@"Integration rejected out-of-range particle state");
        if (stats && !*flags) {
            std::lock_guard lock(stats->lock);
            ++stats->latest.completed;
            // Keep the displayed wall time and phases from the same step.
            if (forceTiming || treeTiming || (!hybrid && !native))
                stats->latest.total = elapsed(start);
            if (forceTiming || treeTiming) {
                stats->latest.cpuTree = result.cpuTree;
                stats->latest.gpuTree = gpuTime(treeTiming);
                stats->latest.force = gpuTime(forceTiming ?: completed);
                stats->latest.integration = forceTiming ? gpuTime(completed) : 0;
            }
            stats->ready = true;
        }
        if (!wait) completionState->busy[slot].store(false);
    }];
    if (treeTiming) [build commit];
    [force commit];
    if (force != integration) [integration commit];
    lastStep_ = integration;
    if (wait) {
        [integration waitUntilCompleted];
        check(integration);
        if (*flags) throw std::runtime_error("Integration rejected out-of-range particle state");
        result.total = elapsed(start);
        result.gpuTree = gpuTime(treeTiming);
        result.gpu = result.gpuTree + gpuTime(force) + (integration != force ? gpuTime(integration) : 0);
        result.force = gpuTime(force);
        result.integration = integration != force ? gpuTime(integration) : 0;
        if (timing) *timing = result;
    }
    return wait ? result.total : elapsed(start);
}
