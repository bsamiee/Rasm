# [METAL_4]

Covers Metal 4 object creation, 3-tier residency sets, `CAMetalLayer.residencySet`, TBDR barriers, pipelined `Frame_slot` rings with `MTLSharedEvent` and `CAMetalDisplayLink`, `metal-cpp` ownership, and `MTL4CounterHeap` pooling.

## [01]-[CREATION]

Devices create Metal 4 objects explicitly without implicit tracking:

| [INDEX] | [OBJECT]               | [METHOD]                                |
| :-----: | :--------------------- | :-------------------------------------- |
|  [01]   | `MTL4CommandQueue`     | `newMTL4CommandQueue`                   |
|  [02]   | `MTL4CommandAllocator` | `newCommandAllocator`                   |
|  [03]   | `MTL4CommandBuffer`    | `newCommandBuffer`                      |
|  [04]   | `MTL4Compiler`         | `newCompilerWithDescriptor:error:`      |
|  [05]   | `MTL4ArgumentTable`    | `newArgumentTableWithDescriptor:error:` |
|  [06]   | `MTLResidencySet`      | `newResidencySetWithDescriptor:error:`  |

- `MTL4ArgumentTableDescriptor` binding counts default to `0`; `maxBufferBindCount` takes the highest kernel buffer index plus `1`, up to `31`

## [02]-[RESIDENCY]

Metal 4 queues make no allocation resident implicitly, and `addAllocation:` takes effect after `commit` alone. Production renderers organize allocations into persistent, transient, and deferred sets so steady-state frames issue zero residency commits:

```objcpp
auto attach_layer_residency(id<MTL4CommandQueue> queue, CAMetalLayer* layer) -> void {
    [queue addResidencySet:layer.residencySet];
}

auto resident_persistent(id<MTL4CommandQueue> queue, NSArray<id<MTLAllocation>>* allocations, NSError** error) -> id<MTLResidencySet> {
    MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
    descriptor.initialCapacity = allocations.count;
    id<MTLResidencySet> const set = [queue.device newResidencySetWithDescriptor:descriptor error:error];
    for (id<MTLAllocation> allocation in allocations) [set addAllocation:allocation];
    [set commit];
    [set requestResidency];
    [queue addResidencySet:set];
    return set;
}
```

- Attach `layer.residencySet` to `MTL4CommandQueue` once at setup so drawable textures remain resident without per-frame commits
- Split residency into persistent (pipelines, LUTs, static meshes), transient (command scratch), and deferred-release sets
- Queues cap attached residency sets at `32`, and committed sets retain their allocations
- `MTLStorageModeMemoryless` textures stay excluded from residency sets and live solely in TBDR render attachments
- `beginCommandBufferWithAllocator:` clears command-buffer-scoped `useResidencySet:` bindings unless queue-attached
- Tensors created from a resident buffer remain separate `MTLAllocation` objects requiring their own residency entry

## [03]-[HEAPS_AND_TBDR]

Heaps default to `MTLHazardTrackingModeUntracked`, so Metal 4 passes order aliased heap allocations through stage barriers rather than fences:
- `makeAliasable` returns storage to its heap, letting subsequent allocations reuse the same `gpuAddress` with prior bytes intact
- Aliasable producers must precede the new allocation's first use across an explicit barrier
- `MTLHeapTypePlacement` heaps require explicit byte offsets sized via `heapBufferSizeAndAlignWithLength:options:`
- Memoryless buffers fail creation with `Invalid storageMode 3`, and API Validation rejects memoryless textures bound to compute encoders
- Apple Silicon TBDR render passes prohibit `.fragment` and `.tile` stages in `afterEncoderStages`; fence compute/dispatch stages alone

## [04]-[PIPELINED_ENCODING]

Instead of blocking the CPU per frame with `dispatch_semaphore_wait`, pair a fixed 2- or 3-slot `Frame_slot` ring (`MTL4CommandAllocator` + `MTL4CommandBuffer` + scratch buffer) with `MTLSharedEvent` completion signaling and `CAMetalDisplayLink` pacing:

```objcpp
struct Frame_slot {
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    uint64_t completion_value{0};
    Frame_slot() = default;
    Frame_slot(const Frame_slot&) = delete;
    auto operator=(const Frame_slot&) -> Frame_slot& = delete;
    Frame_slot(Frame_slot&&) = default;
    auto operator=(Frame_slot&&) -> Frame_slot& = default;
};
```

```objcpp
auto acquire_slot(std::array<Frame_slot, 3>& slots, id<MTLSharedEvent> fence, uint32_t& cursor) noexcept -> Frame_slot& {
    Frame_slot& slot = slots[cursor];
    if (slot.completion_value != 0 && fence.signaledValue < slot.completion_value) {
        [fence waitUntilSignaledValue:slot.completion_value timeoutMS:UINT64_MAX];
    }
    [slot.allocator reset];
    cursor = (cursor + 1) % static_cast<uint32_t>(slots.size());
    return slot;
}
```

```objcpp
auto submit_slot(id<MTL4CommandQueue> queue, Frame_slot& slot, id<MTLSharedEvent> fence, uint64_t& next_ticket,
                 id<CAMetalDrawable> drawable, void (^on_fault)(NSError* error)) noexcept -> void {
    id<MTL4CommandBuffer> cb = slot.commands;
    MTL4CommitOptions* const options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        if (feedback.error != nil) on_fault(feedback.error);
    }];
    slot.completion_value = next_ticket++;
    [queue commit:&cb count:1 options:options];
    [queue signalEvent:fence value:slot.completion_value];
    [drawable present];
}
```

- `MTL4CommandAllocator` serves one command buffer between `beginCommandBufferWithAllocator:` and `endCommandBuffer`
- `reset` on an allocator performs zero synchronization; only call `reset` after `MTLSharedEvent` confirms the prior ticket completed
- `CAMetalDisplayLink` invokes `metalDisplayLink:needsUpdate:` with `targetTimestamp` and `targetPresentationTimestamp`, feeding `acquire_slot`
- `MTL4CommandBuffer` carries no status, error, or GPU timing property; read `error`, `GPUStartTime`, and `GPUEndTime` inside `MTL4CommitFeedback`
- Encoders copy argument table bindings at each dispatch, so one `MTL4ArgumentTable` can be rebound between dispatches safely
- Metal 4 encoders omit `setBytes:`; write small constants into a resident per-frame ring buffer bound through `setAddress:atIndex:`

## [05]-[INDIRECT_COMMANDS]

Indirect command buffers execute via `executeCommandsInBuffer:withRange:` on a Metal 4 compute encoder, with the ICB, referenced buffers, and pipeline states held in a committed residency set:

```objcpp
auto make_indirect(id<MTLComputePipelineState> pipeline, id<MTLBuffer> output, MTLSize grid, id<MTLResidencySet> set) -> id<MTLIndirectCommandBuffer> {
    MTLIndirectCommandBufferDescriptor* const descriptor = [MTLIndirectCommandBufferDescriptor new];
    descriptor.commandTypes = MTLIndirectCommandTypeConcurrentDispatchThreads;
    descriptor.inheritBuffers = NO;
    descriptor.inheritPipelineState = NO;
    descriptor.maxKernelBufferBindCount = 1;
    id<MTLIndirectCommandBuffer> const commands = [pipeline.device newIndirectCommandBufferWithDescriptor:descriptor maxCommandCount:1 options:MTLResourceStorageModeShared];
    id<MTLIndirectComputeCommand> const command = [commands indirectComputeCommandAtIndex:0];
    [command setComputePipelineState:pipeline];
    [command setKernelBuffer:output offset:0 atIndex:0];
    [command concurrentDispatchThreads:grid threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
    [set addAllocation:commands]; [set addAllocation:pipeline]; [set addAllocation:output];
    [set commit];
    return commands;
}
```

- Pipelines executed from an ICB require `supportIndirectCommandBuffers = MTL4IndirectCommandBufferSupportStateEnabled`
- Omitting pipeline states from residency sets passes validation and faults the GPU at runtime (`Caused GPU Address Fault Error`)
- `concurrentDispatchThreads:` requires `MTLIndirectCommandTypeConcurrentDispatchThreads`; `ConcurrentDispatch` faults without validation

## [06]-[METAL_CPP_AND_COUNTERS]

C++26 hosts using `metal-cpp` wrap Metal 4 objects in `NS::TransferPtr` inside scoped `NS::AutoreleasePool` frames so every factory handle (`new*`) transfers ownership without leaks:

```cpp
inline auto make_timestamp_heap(MTL::Device* device, NS::UInteger count) -> NS::SharedPtr<MTL4::CounterHeap> {
    auto pool = NS::TransferPtr(NS::AutoreleasePool::alloc()->init());
    auto desc = NS::TransferPtr(MTL4::CounterHeapDescriptor::alloc()->init());
    desc->setType(MTL4::CounterHeapTypeTimestamp);
    desc->setCount(count);
    NS::Error* error = nullptr;
    return NS::TransferPtr(device->newCounterHeap(desc.get(), &error));
}
```

- `NS::TransferPtr` adopts `+1` objects from `new*` / `alloc()->init()`, while `NS::RetainPtr` retains `+0` autoreleased returns
- `MTL4CounterHeap` writes timestamps via `writeTimestampWithGranularity:` and resolves via `resolveCounterRange:` or GPU `resolveCounterHeap:`
- Hardware caps active `MTL4CounterHeap` instances at `32` per device; pool counter slots and call `invalidateCounterRange:` before reuse
- Sample at least one minimal 1-thread compute pass before resolving timestamps on Apple Silicon so counters flush reliably
