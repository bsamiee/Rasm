# [METAL_4]

## [01]-[RESIDENCY]

Metal 4 queues make nothing resident themselves. Work reaching a resource outside a committed `MTLResidencySet` reads a right value, garbage, or 0 with a nil feedback error, and `addAllocation:` takes effect after `commit` alone:

```objc
id<MTLResidencySet> resident(id<MTL4CommandQueue> queue, NSArray<id<MTLAllocation>>* allocations, NSError** error)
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

- Sets hold argument buffers, tensors, and heaps beside buffers and textures, and a queue takes 32 sets
- Command buffers retain no resource, so a host keeps each one until its feedback handler runs
- Metal 3 queues take a residency set through `addResidencySet:` in place of `useResource:` and `useHeap:` per encoder

## [02]-[BARRIERS]

Dispatches of one encoder, encoders of one command buffer, and command buffers of one queue overlap until a barrier orders them. Missing barriers leave from none to nearly all elements stale in one run, so a single passing run proves no barrier, and no layer reports one:

| [INDEX] | [ORDERED_WORK]                          | [BARRIER]                                                          |
| :-----: | :-------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Earlier and later commands, one encoder | `barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:` |
|  [02]   | Earlier passes before this encoder      | `barrierAfterQueueStages:beforeStages:visibilityOptions:`          |
|  [03]   | This encoder before later passes        | `barrierAfterStages:beforeQueueStages:visibilityOptions:`          |
|  [04]   | Work of another queue                   | `signalEvent:value:`, then `waitForEvent:value:` on its consumer   |

```objc
void encode(
    id<MTL4CommandBuffer> commands,
    id<MTL4ArgumentTable> table,
    id<MTLComputePipelineState> producer,
    id<MTLComputePipelineState> consumer,
    MTLSize grid
)
{
    MTLSize const group = MTLSizeMake(producer.threadExecutionWidth, 1, 1);
    id<MTL4ComputeCommandEncoder> const encoder = [commands computeCommandEncoder];
    [encoder setArgumentTable:table];
    [encoder setComputePipelineState:producer];
    [encoder dispatchThreads:grid threadsPerThreadgroup:group];
    [encoder barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    [encoder setComputePipelineState:consumer];
    [encoder dispatchThreads:grid threadsPerThreadgroup:group];
    [encoder endEncoding];
}
```

## [03]-[SUBMISSION]

`MTL4CommandBuffer` has no status, error, or GPU time. `MTL4CommitOptions` feedback holds `error`, `GPUStartTime`, and `GPUEndTime`:

```objc
NSError* commit(id<MTL4CommandQueue> queue, id<MTL4CommandBuffer> commands)
{
    __block NSError* failure = nil;
    dispatch_semaphore_t const done = dispatch_semaphore_create(0);
    MTL4CommitOptions* const options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        failure = feedback.error;
        dispatch_semaphore_signal(done);
    }];
    [queue commit:&commands count:1 options:options];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return failure;
}
```

- Command buffers are reused right after `commit`, and an `MTL4CommandAllocator` resets only after work encoded from it completes
- Argument tables are read at each dispatch or draw, so a table changes between dispatches without a copy
- Metal 4 encoders have no `setBytes:`, so constants sit in a resident buffer bound through `setAddress:atIndex:`
- `MTL4ArgumentTableDescriptor.initializeBindings` defaults to NO, so an unset entry is undefined, and YES makes it nil
