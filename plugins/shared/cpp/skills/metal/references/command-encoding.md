# [COMMAND_ENCODING]

## [01]-[BINDINGS]

Build the argument table and referenced resource list from the same typed binding data on the executing device.

- Size each binding range to one past its highest occupied index, including the slots consumed by a reflected resource array
- Enable `initializeBindings` for initial nil entries and clear stale bindings when reusing a table
- Reuse a table after encoding its draw or dispatch, when Metal captures the binding values
- Use independent tables for concurrent recording or render stages with different live bindings
- Retain allocations referenced by GPU addresses or resource IDs until completion, including resources reachable through argument buffers
- Declare indirect access ranges and stages with their bindings so residency and barriers cover the shader's actual reads and writes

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

- Attach `CAMetalLayer.residencySet` once per layer and queue pairing to keep drawable textures resident
- Retain resource objects referenced by the recording, including texture views and heap members, through the last GPU use
- Give shared allocations one set per owner or track owners in a shared set, since Metal ignores repeated membership in one set
- Remove allocations after their last GPU use. Queue detachment affects later commits, while set membership changes reach active users
- Balance `requestResidency` with `endResidency` when preparing a set ahead of submission
- Estimate memory pressure from distinct resident allocations and `recommendedMaxWorkingSetSize`. Sets can overlap and the recommendation is advisory
- Keep within the 32-set attachment limits for queues and command buffers and reuse sets by allocation lifetime
- Residency sets hold allocations. A heap entry makes the heap resident, and a memoryless attachment needs no entry
- Reapply `useResidencySet:` after `beginCommandBufferWithAllocator:` clears the previous recording's attachments

## [03]-[HEAPS_AND_TBDR]

For placement heaps, derive byte ranges with `heapBufferSizeAndAlignWithLength:options:` or `heapTextureSizeAndAlignWithDescriptor:` and use aligned offsets. With automatic heaps, `makeAliasable` allows subsequent allocations to reuse the old resource's storage.

- Resolve overlapping storage through texture parents, buffer-backed views, IOSurface planes, and placement heap ranges
- Track distinct nonaliasable allocations in automatic heaps independently
- Record byte and subresource ranges when the backing layout exposes them
- State the uses a texture has and no more, as `shaderWrite`, `pixelFormatView`, and `unknown` turn lossless compression off before Apple10
- For repeated reads of CPU uploads, consider `optimizeContentsForGPUAccess:` or a copy into private storage when the savings cover the transfer
- Order an old allocation's final access before a new alias's first access with `MTL4VisibilityOptionResourceAlias`
- Barrier against `MTLStageResourceState` after a sparse mapping update

On tile-based deferred renderers, use a separate render pass and interpass synchronization when the whole fragment or tile stage must complete.

## [04]-[PIPELINED_ENCODING]

Frame `ticket` takes the allocator at `ticket % ring.size()` after completion of its previous use. The ring is nonempty. One queue submits consecutive tickets starting at 1 and signals an initially zero event after each commit.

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

- Call `[queue signalEvent:finished value:ticket]` after each commit. On an acquisition timeout leave the slot intact and the ticket unissued
- Begin a command buffer again after its commit. Ending its previous recording released the allocator for further encoding
- Reset the allocator only after every submission that uses its memory completes
- Use `CAMetalDisplayLink`'s `targetTimestamp` for submission pacing and `targetPresentationTimestamp` for display timing
- Present display-link drawables with `present` before the deadline. Pace a lower rate by choosing which updates to submit
- Keep a path to presentation under sustained lateness. Dropping every late frame can starve the display
- A `presentedTime` of 0 indicates a dropped drawable. Redraw a still-needed picture on the next visible update and avoid retries under occlusion
- Pause an on-demand display link while content, input and size stay unchanged. Resume on the next change
- Bind per-submission constant storage with `setAddress:atIndex:` and keep it intact until GPU completion

One event value represents a prefix of ordered work. Use separate events for independent producers. A higher signal can satisfy a lower wait, and a timed-out Metal 4 queue wait lets later work proceed.

An ordered GPU consumer can read a pending result. Track the producer with that result and discard dependent history or cache entries on failure. Publish a successful result only after `addFeedbackHandler:` reports success for its dependencies. Before any CPU read, including a count that sizes later work, also complete the required transfer or synchronization.

Let the submission own its resources, indirect references and leases through the last GPU access. Keep callback state and the code it calls alive until the callback returns, even when the caller has timed out.

Choose synchronization by dependency scope. `barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:` orders commands within one pass. `barrierAfterQueueStages:beforeStages:visibilityOptions:` delays consumer stages in the current and later passes until producer stages from earlier passes complete. `barrierAfterStages:beforeQueueStages:visibilityOptions:` delays consumer stages in later passes until producer stages in the current and earlier passes complete.

Use `updateFence:afterEncoderStages:` and `waitForFence:beforeEncoderStages:` for a known producer and consumer on the same queue. Use `MTL4VisibilityOptionDevice` to flush writes to the device coherence point. `MTL4VisibilityOptionNone` orders execution without a cache flush.

- Order exact conflicting accesses by backing storage and stages. Residency and CPU order leave overlapping GPU accesses unsynchronized
- Chain barriers through commands or fence operations in the intermediate stage. An empty stage supplies no dependency
- When an external encoder supplies a fence, bridge alias visibility with a fence wait in a supported stage followed by a resource-alias barrier

## [05]-[INDIRECT_COMMANDS]

Execute indirect commands with `executeCommandsInBuffer:withRange:` on an `MTL4ComputeCommandEncoder`. Make the ICB and its bound buffers and pipeline states resident.

```objcpp
auto make_indirect(id<MTLComputePipelineState> pipeline, id<MTLBuffer> output, MTLSize grid, MTLSize group, id<MTLResidencySet> set)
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
        [command concurrentDispatchThreads:grid threadsPerThreadgroup:group];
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
- `dispatchThreadsWithIndirectBuffer:` reads grid and group shape from `MTLDispatchThreadsIndirectArguments` at a 4-byte aligned address
- `dispatchThreadgroupsWithIndirectBuffer:threadsPerThreadgroup:` reads `MTLDispatchThreadgroupsIndirectArguments` under a host group shape
- Derive indirect group geometry from its consumer pipeline. Exact-thread grid dimensions are multiples of required threadgroup dimensions
- Synchronize the stages of the commands inside an ICB. `executeCommandsInBuffer:withRange:` has no pipeline stage of its own

## [06]-[METAL_CPP_AND_COUNTERS]

`metal-cpp` factories (`new*`, `alloc()->init()`) return `+1` objects `NS::TransferPtr` adopts, and `NS::RetainPtr` retains autoreleased ones:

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
- Write `writeTimestampIntoHeap:atIndex:` between passes to sample after prior work completes without implying when later work starts
- Resolve with `resolveCounterRange:` on the CPU or `resolveCounterHeap:withRange:intoBuffer:waitFence:updateFence:` on the GPU
- Resolve on the CPU after GPU writes finish. A shared event signaled after the writing commit suffices. Invalidate only while the heap is idle
- Order consumers of a GPU resolve after `MTLStageBlit`. Size the destination from the device’s counter entry size and the resolved range
- Pool slots across submissions. The [feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=9) limit heaps to 32 per process
- A timestamp follows prior work and permits later work to overlap. Precise granularity requests finer detail and can perturb scheduling
- Subtract GPU times as `double`, as `float` seconds of host time step by milliseconds after a day of uptime
- Relaxed samples can group at pass boundaries. A zero from an invalidated slot gives no measurement
- Where only four distinct precise stamps resolve per encoder, time three consecutive intervals per pass. Use command-buffer timestamps around blits
- `kernelStartTime` and `kernelEndTime` of an `MTLCommandBuffer` time driver scheduling on the CPU, never kernel execution

Pipeline timing and hardware counters answer different questions. Use commit feedback's GPU interval for scheduling, and a trace for overlap, occupancy, cache activity, and bandwidth.

```bash
xcrun xctrace record --template 'Metal System Trace' --instrument 'Metal GPU Counters' --output "$trace" --launch -- "$program"
```

- `gpu-performance-state-intervals` rows show clock changes, which alter timings with no change of code
- `graphics-compiler-activity-intervals` rows inside a measured window mark a pipeline compiled too late
- `graphics-compiler-spill-events` rows name kernels whose registers spilled to memory
- Inspect per-pass timings alongside the GPU timeline. Command-buffer intervals overlap and isolated counter collection can serialize passes
- Correlate low occupancy with launch size, stage overlap, register spills, and threadgroup or imageblock memory
