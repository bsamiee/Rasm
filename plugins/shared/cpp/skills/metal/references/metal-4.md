# [METAL_4]

## [01]-[CREATION]

Devices create each Metal 4 object:

| [INDEX] | [OBJECT]               | [METHOD]                                |
| :-----: | :--------------------- | :-------------------------------------- |
|  [01]   | `MTL4CommandQueue`     | `newMTL4CommandQueue`                   |
|  [02]   | `MTL4CommandAllocator` | `newCommandAllocator`                   |
|  [03]   | `MTL4CommandBuffer`    | `newCommandBuffer`                      |
|  [04]   | `MTL4Compiler`         | `newCompilerWithDescriptor:error:`      |
|  [05]   | `MTL4ArgumentTable`    | `newArgumentTableWithDescriptor:error:` |
|  [06]   | `MTLResidencySet`      | `newResidencySetWithDescriptor:error:`  |

- `MTL4ArgumentTableDescriptor` binding counts default to 0, and `maxBufferBindCount` takes the highest buffer index a kernel reads plus 1, at most 31

## [02]-[RESIDENCY]

Metal 4 queues make nothing resident themselves, and `addAllocation:` takes effect after `commit` alone:

```objcpp
#import <Metal/Metal.h>

inline id<MTLResidencySet> resident(id<MTL4CommandQueue> queue, NSArray<id<MTLAllocation>>* allocations, NSError** error)
{
    MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
    descriptor.initialCapacity = allocations.count;
    id<MTLResidencySet> const set = [queue.device newResidencySetWithDescriptor:descriptor error:error];
    for (id<MTLAllocation> allocation in allocations) {
        [set addAllocation:allocation];
    }
    [set commit];
    [set requestResidency];
    [queue addResidencySet:set];
    return set;
}
```

- Sets hold buffers, textures, heaps, and tensors, and a tensor made from a resident buffer is an allocation of its own
- Queues take 32 sets, and a set retains its allocations
- `beginCommandBufferWithAllocator:` drops each set a command buffer took through `useResidencySet:`, and a host adds each again after it
- Metal 3 queues take a residency set through `addResidencySet:` in place of `useResource:` and `useHeap:` per encoder

## [03]-[ENCODING]

Dispatches of one encoder, encoders of one command buffer, and command buffers of one queue overlap until a barrier orders them:

| [INDEX] | [ORDERED_WORK]                          | [BARRIER]                                                          |
| :-----: | :-------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Earlier and later commands, one encoder | `barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:` |
|  [02]   | Earlier passes before this encoder      | `barrierAfterQueueStages:beforeStages:visibilityOptions:`          |
|  [03]   | This encoder before later passes        | `barrierAfterStages:beforeQueueStages:visibilityOptions:`          |

`MTL4CommandBuffer` has no status, error, or GPU time, and feedback of `MTL4CommitOptions` holds `error`, `GPUStartTime`, and `GPUEndTime`:

```objcpp
#import <Metal/Metal.h>

inline NSError* run(
    id<MTL4CommandQueue> queue,
    id<MTL4CommandAllocator> allocator,
    id<MTL4ArgumentTable> table,
    id<MTLComputePipelineState> producer,
    id<MTLComputePipelineState> consumer,
    MTLSize grid
)
{
    id<MTL4CommandBuffer> commands = [queue.device newCommandBuffer];
    [commands beginCommandBufferWithAllocator:allocator];
    id<MTL4ComputeCommandEncoder> const encoder = [commands computeCommandEncoder];
    [encoder setArgumentTable:table];
    [encoder setComputePipelineState:producer];
    [encoder dispatchThreads:grid threadsPerThreadgroup:MTLSizeMake(producer.threadExecutionWidth, 1, 1)];
    [encoder barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    [encoder setComputePipelineState:consumer];
    [encoder dispatchThreads:grid threadsPerThreadgroup:MTLSizeMake(consumer.threadExecutionWidth, 1, 1)];
    [encoder endEncoding];
    [commands endCommandBuffer];
    __block NSError* failure = nil;
    dispatch_semaphore_t const done = dispatch_semaphore_create(0);
    MTL4CommitOptions* const options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        failure = feedback.error;
        dispatch_semaphore_signal(done);
    }];
    [queue commit:&commands count:1 options:options];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    [allocator reset];
    return failure;
}
```

- `MTL4CommandAllocator` serves one command buffer between `beginCommandBufferWithAllocator:` and `endCommandBuffer`
- `reset` of an allocator waits for nothing, and runs after every command buffer encoded from it completes
- Encoders copy an argument table's bindings at each dispatch, and one table takes new bindings between dispatches
- Metal 4 encoders have no `setBytes:`, and constants sit in a resident buffer bound through `setAddress:atIndex:`
