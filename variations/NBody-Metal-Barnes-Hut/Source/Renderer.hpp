#pragma once
#include <Metal/Metal.h>
#include <array>
#include <memory>
#include "Octree.hpp"

struct StepTiming {
    double total = 0, encode = 0, cpuTree = 0, gpu = 0;
    uint64_t completed = 0;
    double gpuTree = 0, force = 0, integration = 0;
};

class Renderer {
public:
    Renderer(id<MTLDevice> device, NSURL* metallibURL, uint32_t n, ForceConfig config = {});
    void uploadInitialData(const float* posXYZW, const float* velXYZW, const float* mass);
    // A negative result indicates asynchronous backpressure.
    double step(float dt, bool wait = true, float gravity = 1, float central = 1,
                StepTiming* timing = nullptr);
    id<MTLBuffer> positionBuffer() const { return pos_; }
    id<MTLBuffer> accelerationBuffer() const { return acc_; }
    id<MTLBuffer> velocityBuffer() const { return vel_; }
    id<MTLCommandQueue> commandQueue() const { return queue_; }
    id<MTLBuffer> treeBuffer() const { return nodes_; }
    id<MTLBuffer> treeOrderBuffer() const { return order_; }
    uint64_t allocatedBytes() const;
    bool completedTiming(StepTiming& result) const;
    bool integrationRejected() const;
    ForceConfig config() const { return config_; }
private:
    void encodeTree(id<MTLCommandBuffer> cb);
    id<MTLBuffer> allocate(NSUInteger bytes, MTLResourceOptions storage = MTLResourceStorageModeShared);
    id<MTLComputePipelineState> pipeline(NSString* name);
    id<MTLDevice> device_;
    id<MTLCommandQueue> queue_;
    id<MTLLibrary> library_;
    id<MTLComputePipelineState> tiled_, treeForce_, pack_, integrate_;
    id<MTLBuffer> pos_, vel_, mass_, acc_, nodes_, order_, packed_, sampledIDs_;
    id<MTLComputePipelineState> bounds_, root_, split_, advance_, rootHistogram_, rootPrefix_, rootScatter_;
    id<MTLBuffer> partial_, frontier_, indirect_, scratch_, rootTiles_;
    id<MTLCommandBuffer> lastStep_;
    Octree tree_;
    struct CompletionState;
    std::shared_ptr<CompletionState> completion_;
    std::array<id<MTLBuffer>, 3> integrationFaults_;
    uint32_t n_;
    ForceConfig config_;
    bool parallelRoot() const { return n_ >= 32768 && config_.depth > 0; }
    uint32_t nodeCapacity_ = 0;
    uint32_t stepsEncoded_ = 0;
    uint64_t allocated_ = 0;
    struct Diagnostics;
    std::shared_ptr<Diagnostics> diagnostics_;
};
