# [METAL_4]

Covers Metal 4 objects from creation to commit.

## [01]-[CREATION]

`MTLDevice` creates each object:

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

Metal 4 makes allocations in committed residency sets resident while executing the command buffers to which they apply. Attach a nonempty set:

```objcpp
auto resident(id<MTL4CommandQueue> queue, std::span<const id<MTLAllocation>> allocations, NSError** error) -> id<MTLResidencySet> {
    MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
    descriptor.initialCapacity = allocations.size();
    const id<MTLResidencySet> set = [queue.device newResidencySetWithDescriptor:descriptor error:error];
    if (set == nil) return nil;
    [set addAllocations:allocations.data() count:allocations.size()];
    [set commit];
    [queue addResidencySet:set];
    return set;
}
```

- `[queue addResidencySet:layer.residencySet]` runs once per `CAMetalLayer` and keeps drawable textures resident
- Sets split by lifetime (persistent, per frame, awaiting release), so frames that allocate nothing commit none
- `requestResidency` can prepare a set ahead of submission; balance explicit residency with `endResidency`
- Queues cap attached residency sets at `32`, and committed sets retain their allocations
- Memoryless textures exist as render attachments alone and take no residency entry
- `beginCommandBufferWithAllocator:` clears sets a command buffer took through `useResidencySet:`
- Tensors made from a resident buffer are their own `MTLAllocation` and take their own entry

## [03]-[HEAPS_AND_TBDR]

Heaps default to `MTLHazardTrackingModeUntracked`, so Metal 4 passes order aliased heap allocations through stage barriers rather than fences:
- `makeAliasable` irrevocably permits future heap allocations to alias storage; neither address reuse nor contents of the new resource are guaranteed
- Aliasable producers must precede the new allocation's first use across an explicit barrier
- `MTLHeapTypePlacement` heaps require explicit byte offsets sized via `heapBufferSizeAndAlignWithLength:options:`
- Memoryless buffers fail creation with `Invalid storageMode 3`, and API Validation rejects memoryless textures bound to compute encoders
- Barriers of Apple GPU render passes refuse `.fragment` and `.tile` in `afterEncoderStages`

## [04]-[PIPELINED_ENCODING]

Frame `ticket` takes the allocator at `ticket % ring.size()` after completion of its previous use. The ring is nonempty and tickets start at 1:

```objcpp
auto acquire(std::span<const id<MTL4CommandAllocator>> ring, id<MTLSharedEvent> finished, uint64_t ticket) -> id<MTL4CommandAllocator> {
    if (![finished waitUntilSignaledValue:std::sub_sat(ticket, uint64_t{ring.size()}) timeoutMS:UINT64_MAX]) return nil;
    const id<MTL4CommandAllocator> allocator = ring[ticket % ring.size()];
    [allocator reset];
    return allocator;
}

auto present(id<MTL4CommandQueue> queue, id<MTL4CommandBuffer> commands, id<CAMetalDrawable> drawable, MTL4CommitOptions* options) -> void {
    [queue waitForDrawable:drawable];
    [queue commit:&commands count:1 options:options];
    [queue signalDrawable:drawable];
    [drawable present];
}
```

- `[queue signalEvent:finished value:ticket]` follows each commit
- One `MTL4CommandBuffer` begins again right after its commit, as its allocator holds the encoded commands
- `MTL4CommandAllocator` serves one command buffer between `beginCommandBufferWithAllocator:` and `endCommandBuffer`
- Dispatches, encoders, and command buffers of one queue overlap until a barrier taking `MTL4VisibilityOptionDevice` orders their reads and writes
- `barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:` orders commands inside one encoder
- `barrierAfterQueueStages:beforeStages:visibilityOptions:` makes one encoder wait for earlier encoders of its queue
- `barrierAfterStages:beforeQueueStages:visibilityOptions:` makes later encoders of the queue wait for this one
- `CAMetalDisplayLink` paces frames, its `metalDisplayLink:needsUpdate:` update holding the drawable and `targetPresentationTimestamp`
- `addFeedbackHandler:` of `MTL4CommitOptions` receives the `error`, `GPUStartTime`, and `GPUEndTime` of a commit
- Encoders copy argument table bindings at each dispatch, so one `MTL4ArgumentTable` rebinds between dispatches
- Small constants go into a resident buffer region per ticket, bound through `setAddress:atIndex:`

## [05]-[INDIRECT_COMMANDS]

Indirect command buffers execute via `executeCommandsInBuffer:withRange:` on a Metal 4 compute encoder, with the ICB, referenced buffers, and pipeline states held in a committed residency set:

```objcpp
auto make_indirect(id<MTLComputePipelineState> pipeline, id<MTLBuffer> output, MTLSize grid, id<MTLResidencySet> set)
    -> id<MTLIndirectCommandBuffer> {
    MTLIndirectCommandBufferDescriptor* const descriptor = [MTLIndirectCommandBufferDescriptor new];
    descriptor.commandTypes = MTLIndirectCommandTypeConcurrentDispatchThreads;
    descriptor.inheritBuffers = NO;
    descriptor.inheritPipelineState = NO;
    descriptor.maxKernelBufferBindCount = 1;
    const id<MTLIndirectCommandBuffer> commands = [pipeline.device newIndirectCommandBufferWithDescriptor:descriptor
                                                                                          maxCommandCount:1
                                                                                                  options:MTLResourceStorageModeShared];
    if (commands == nil) return nil;
    const id<MTLIndirectComputeCommand> command = [commands indirectComputeCommandAtIndex:0];
    [command setComputePipelineState:pipeline];
    [command setKernelBuffer:output offset:0 atIndex:0];
    [command concurrentDispatchThreads:grid threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
    const std::array<id<MTLAllocation>, 3> allocations{commands, pipeline, output};
    [set addAllocations:allocations.data() count:allocations.size()];
    [set commit];
    return commands;
}
```

- Pipelines executed from an ICB require `supportIndirectCommandBuffers = MTL4IndirectCommandBufferSupportStateEnabled`
- Pipeline states absent from every residency set pass validation and fault the GPU (`Caused GPU Address Fault Error`)
- `concurrentDispatchThreads:` requires `MTLIndirectCommandTypeConcurrentDispatchThreads`; `ConcurrentDispatch` faults without validation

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

- `MTL4CounterHeap` writes timestamps via `writeTimestampWithGranularity:` and resolves via `resolveCounterRange:` or GPU `resolveCounterHeap:`
- Pool counter slots, then wait for GPU use to finish before resolving on the CPU or calling `invalidateCounterRange:`
- Metal 4 limits performance counter heaps to 32 per process
- Timestamp sampling can depend on granularity. A one-thread compute pass has resolved missing samples on Apple silicon; confirm with a capture
