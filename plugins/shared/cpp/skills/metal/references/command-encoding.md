# [COMMAND_ENCODING]

## [01]-[CREATION]

Create queues, command storage, and binding tables on the device that executes the work.

| [INDEX] | [OBJECT]               | [METHOD]                                |
| :-----: | :--------------------- | :-------------------------------------- |
|  [01]   | `MTL4CommandQueue`     | `newMTL4CommandQueue`                   |
|  [02]   | `MTL4CommandAllocator` | `newCommandAllocator`                   |
|  [03]   | `MTL4CommandBuffer`    | `newCommandBuffer`                      |
|  [04]   | `MTL4Compiler`         | `newCompilerWithDescriptor:error:`      |
|  [05]   | `MTL4ArgumentTable`    | `newArgumentTableWithDescriptor:error:` |
|  [06]   | `MTLResidencySet`      | `newResidencySetWithDescriptor:error:`  |

- Size each binding range to its highest used index plus one
- Set every live binding when reusing a table. Use `initializeBindings` when unfilled slots must start nil

## [02]-[RESIDENCY]

Commit residency set membership before submitting its users. Use queue-level sets for persistent allocations and `useResidencySet:` for submission-local allocations.

```objcpp
auto resident(id<MTL4CommandQueue> queue, std::span<const id<MTLAllocation>> allocations) -> std::expected<id<MTLResidencySet>, NSError*> {
    MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
    descriptor.initialCapacity = allocations.size();
    NSError* failure = nil;
    const id<MTLResidencySet> set = [queue.device newResidencySetWithDescriptor:descriptor error:&failure];
    return (set != nil ? std::expected<id<MTLResidencySet>, NSError*>{set} : std::unexpected{failure}).transform([&](id<MTLResidencySet> created) {
        [created addAllocations:allocations.data() count:allocations.size()];
        [created commit];
        [queue addResidencySet:created];
        return created;
    });
}
```

- `[queue addResidencySet:layer.residencySet]` runs once per `CAMetalLayer` and keeps drawable textures resident
- Batch membership changes by allocation lifetime. Defer removal until the last user completes because changes can take effect during GPU execution
- `requestResidency` can prepare a set ahead of submission; balance explicit residency with `endResidency`
- Queues cap attached residency sets at `32`, and committed sets retain their allocations
- Memoryless textures exist as render attachments alone and take no residency entry
- `beginCommandBufferWithAllocator:` clears sets a command buffer took through `useResidencySet:`

## [03]-[HEAPS_AND_TBDR]

For placement heaps, derive byte ranges with `heapBufferSizeAndAlignWithLength:options:` or `heapTextureSizeAndAlignWithDescriptor:` and use aligned offsets. With automatic heaps, `makeAliasable` allows subsequent allocations to reuse the old resource's storage. Order the old resource's final access before the new resource's first access and use `MTL4VisibilityOptionResourceAlias` for aliased virtual addresses.

On tile-based deferred renderers, use a separate render pass and interpass synchronization when the whole fragment or tile stage must complete.

## [04]-[PIPELINED_ENCODING]

Frame `ticket` takes the allocator at `ticket % ring.size()` after completion of its previous use. The ring is nonempty and tickets start at 1:

```objcpp
auto acquire(std::span<const id<MTL4CommandAllocator>> ring, id<MTLSharedEvent> finished, uint64_t ticket, uint64_t timeout_ms)
    -> std::optional<id<MTL4CommandAllocator>> {
    const uint64_t previous = std::sub_sat(ticket, uint64_t{ring.size()});
    const bool reusable = finished.signaledValue >= previous || [finished waitUntilSignaledValue:previous timeoutMS:timeout_ms];
    return (reusable ? std::optional{ring[ticket % ring.size()]} : std::nullopt).transform([](id<MTL4CommandAllocator> allocator) {
        [allocator reset];
        return allocator;
    });
}

auto present(id<MTL4CommandQueue> queue, id<MTL4CommandBuffer> commands, id<CAMetalDrawable> drawable, MTL4CommitOptions* options) -> void {
    [queue waitForDrawable:drawable];
    [queue commit:&commands count:1 options:options];
    [queue signalDrawable:drawable];
    [drawable present];
}
```

- Serialize submissions in ticket order and call `[queue signalEvent:finished value:ticket]` after each commit
- One `MTL4CommandBuffer` begins again right after its commit, as its allocator holds the encoded commands
- `MTL4CommandAllocator` serves one command buffer between `beginCommandBufferWithAllocator:` and `endCommandBuffer`
- `CAMetalDisplayLink` supplies a drawable and `targetPresentationTimestamp` to `metalDisplayLink:needsUpdate:` for frame pacing
- `addFeedbackHandler:` of `MTL4CommitOptions` receives the `error`, `GPUStartTime`, and `GPUEndTime` of a commit
- Consecutive commits overlap on the GPU unless a queue barrier orders them, so one commit's interval includes time another commit ran
- Encoders snapshot argument table bindings at dispatch or draw
- Bind per-submission constant storage with `setAddress:atIndex:` and keep it intact until GPU completion
- Reuse an allocator, staging slice or aliased resource only after its last user completes. Track the last ticket on the resource's actual queue
- Keep admission bounded by available frame slots. In an interactive callback, keep the latest pending frame when all slots are busy

Choose synchronization by dependency scope. `barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:` orders commands within one pass. `barrierAfterQueueStages:beforeStages:visibilityOptions:` delays consumer stages in the current and later passes until producer stages from earlier passes complete. `barrierAfterStages:beforeQueueStages:visibilityOptions:` delays consumer stages in later passes until producer stages in the current and earlier passes complete.

Use `updateFence:afterEncoderStages:` and `waitForFence:beforeEncoderStages:` to order a known pair of passes. Use `MTL4VisibilityOptionDevice` to flush writes to the device coherence point. `MTL4VisibilityOptionNone` orders execution without a cache flush.

## [05]-[INDIRECT_COMMANDS]

Execute indirect commands with `executeCommandsInBuffer:withRange:` on an `MTL4ComputeCommandEncoder`. Make the ICB and its bound buffers and pipeline states resident.

```objcpp
auto make_indirect(id<MTLComputePipelineState> pipeline, id<MTLBuffer> output, MTLSize grid, id<MTLResidencySet> set)
    -> std::optional<id<MTLIndirectCommandBuffer>> {
    MTLIndirectCommandBufferDescriptor* const descriptor = [MTLIndirectCommandBufferDescriptor new];
    descriptor.commandTypes = MTLIndirectCommandTypeConcurrentDispatchThreads;
    descriptor.inheritBuffers = NO;
    descriptor.inheritPipelineState = NO;
    descriptor.maxKernelBufferBindCount = 1;
    const id<MTLIndirectCommandBuffer> commands = [pipeline.device newIndirectCommandBufferWithDescriptor:descriptor
                                                                                          maxCommandCount:1
                                                                                                  options:MTLResourceStorageModeShared];
    return (commands != nil ? std::optional{commands} : std::nullopt).transform([&](id<MTLIndirectCommandBuffer> created) {
        const id<MTLIndirectComputeCommand> command = [created indirectComputeCommandAtIndex:0];
        [command setComputePipelineState:pipeline];
        [command setKernelBuffer:output offset:0 atIndex:0];
        [command concurrentDispatchThreads:grid threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
        const std::array<id<MTLAllocation>, 3> allocations{created, pipeline, output};
        [set addAllocations:allocations.data() count:allocations.size()];
        [set commit];
        return created;
    });
}
```

- Set `supportIndirectCommandBuffers` to `MTL4IndirectCommandBufferSupportStateEnabled` when compiling an ICB pipeline
- Thread count uses `MTLIndirectCommandTypeConcurrentDispatchThreads` and `concurrentDispatchThreads:threadsPerThreadgroup:`
- Group count uses `MTLIndirectCommandTypeConcurrentDispatch` and `concurrentDispatchThreadgroups:threadsPerThreadgroup:`
- Synchronize the stages of the commands inside an ICB. `executeCommandsInBuffer:withRange:` has no pipeline stage of its own

## [06]-[COUNTERS]

In metal-cpp, `NS::TransferPtr` adopts a returned `+1` object and `NS::RetainPtr` keeps a borrowed or autoreleased object:

```cpp
inline auto make_timestamp_heap(MTL::Device* device, NS::UInteger count, NS::Error** error) -> NS::SharedPtr<MTL4::CounterHeap> {
    const auto descriptor = NS::TransferPtr(MTL4::CounterHeapDescriptor::alloc()->init());
    descriptor->setType(MTL4::CounterHeapTypeTimestamp);
    descriptor->setCount(count);
    return NS::TransferPtr(device->newCounterHeap(descriptor.get(), error));
}
```

- Write compute timestamps with `writeTimestampWithGranularity:intoHeap:atIndex:`
- Write render timestamps with `writeTimestampWithGranularity:afterStage:intoHeap:atIndex:`
- Use `writeTimestampIntoHeap:atIndex:` between encoders when measuring across passes
- Resolve with `resolveCounterRange:` on the CPU or `resolveCounterHeap:withRange:intoBuffer:waitFence:updateFence:` on the GPU
- Pool counter slots, and before a CPU resolve or `invalidateCounterRange:` wait on an `MTLSharedEvent` signalled after the writing commit
- Metal limits performance counter heaps to 32 per process
- Use relaxed granularity for pass timing. A precise timestamp can split the encoder and change scheduling
- Treat missing or coalesced samples as unavailable. Preserve overlap when interpreting GPU intervals from concurrent passes
- `kernelStartTime` and `kernelEndTime` of an `MTLCommandBuffer` time driver scheduling on the CPU, never kernel execution

Use Metal System Trace to distinguish CPU encoding, queue starvation, dependencies and GPU execution. GPU counters explain the limiting pass after the concurrent timeline locates it.

```bash
xcrun xctrace record --template 'Metal System Trace' --instrument 'Metal GPU Counters' --output "$trace" --launch -- "$program"
```

- `gpu-performance-state-intervals` rows show clock changes, which alter timings with no change of code
- `graphics-compiler-activity-intervals` rows inside a measured window mark a pipeline compiled too late
- `graphics-compiler-spill-events` rows name kernels whose registers spilled to memory
- Use isolated counters for bandwidth, occupancy and limiters. Correlate isolating a pass with its overlap in the normal schedule
- Track input-to-present latency for interactive workloads. Bound queued frames to keep work that no longer matches input out of the GPU schedule
