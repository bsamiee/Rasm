# [MEASUREMENT]

## [01]-[TIMESTAMPS]

Each source counts in its own unit:

| [INDEX] | [SOURCE]                     | [UNIT]                             | [COVERS]                     |
| :-----: | :--------------------------- | :--------------------------------- | :--------------------------- |
|  [01]   | `GPUStartTime`, `GPUEndTime` | Seconds                            | Whole command buffer         |
|  [02]   | `MTLCounterSampleBuffer`     | Nanoseconds                        | Encoder, at stage boundaries |
|  [03]   | `MTL4CounterHeap`            | Ticks of `queryTimestampFrequency` | Commands between writes      |

- Dividing row 02 by `queryTimestampFrequency` gives a wrong time, as that frequency scales row 03 alone
- Apple GPUs answer YES to `supportsCounterSampling:` at stage boundaries alone, and `counterSets` holds `timestamp` alone
- Units are proven by one encoder filling one command buffer, where row 02 or 03 equals row 01

```objc
double seconds(id<MTLDevice> device, id<MTL4CounterHeap> heap)
{
    MTL4TimestampHeapEntry entries[2] = {};
    [[heap resolveCounterRange:NSMakeRange(0, 2)] getBytes:entries length:sizeof entries];
    return static_cast<double>(entries[1].timestamp - entries[0].timestamp) / static_cast<double>([device queryTimestampFrequency]);
}
```

`writeTimestampWithGranularity:intoHeap:atIndex:` fills that heap inside a compute encoder, and `resolveCounterRange:` reads it after commit feedback.

## [02]-[COMPARISON]

Kernels compare in one process on one build:
1. Create every pipeline state, MetalFX scaler, and MPSGraph executable before a first timing, and discard each kernel's first runs
2. Alternate kernels on the same input (A, B, A, B), and add a second copy of A as a control
3. Take GPU times of encoders, and discard a run where A and its copy differ as much as A and B
4. Read thermal state and other GPU clients beside each run (`ProcessInfo.thermalState`, `powermetrics --samplers gpu_power`)
5. Profile with fixed GPU clocks through a capture: `gpudebug --oneshot -t <trace> -c "profile run --gpu-state high --exec serial"`

## [03]-[CAPTURES]

Captures of a command-line program run headless:
1. Launch with `MTL_CAPTURE_ENABLED=1`
2. Create a device before `supportsDestination:MTLCaptureDestinationGPUTraceDocument`, which answers NO until one exists
3. Start an `MTLCaptureDescriptor` with `outputURL` set to a `.gputrace` path
4. Read: `gpudebug --oneshot -q -t <trace> -c "go commands/cb0/ce0/disp0" -c "fetch compute/buf[0]"`, which prints the file it wrote

- `gpucapture start` captures a running program without capture code, launched with `MTL_CAPTURE_ENABLED=1`

## [04]-[SHADER_LOGGING]

Messages of `os_log_default` reach a host only where both hold:
- Library compiled with `-fmetal-enable-logging`, as without it calls compile away in silence
- `MTLLogState` with `addLogHandler:` set on a queue descriptor, command buffer descriptor, or `MTL4CommandBufferOptions`

## [05]-[MEMORY]

| [INDEX] | [READING]                        | [COUNTS]                                                     |
| :-----: | :------------------------------- | :----------------------------------------------------------- |
|  [01]   | `MTLDevice.currentAllocatedSize` | Resources and whole heaps from creation to release           |
|  [02]   | `phys_footprint`                 | Pages the GPU or CPU touched, until the system reclaims them |

- Heap sub-allocations and memoryless textures add nothing to `currentAllocatedSize`
- `phys_footprint` drops after a delay, so a reading right after release still holds released memory
- `MTLPurgeableStateEmpty` leaves `currentAllocatedSize` unchanged

## [06]-[TEXTURE_COMPRESSION]

`heapTextureSizeAndAlignWithDescriptor:` shows lossless compression by a size above a texture's own bytes. Each of these turns compression off:
- `MTLTextureUsageShaderWrite`, `MTLTextureUsageShaderAtomic`, `MTLTextureUsagePixelFormatView`, or `MTLTextureUsageUnknown`
- `allowGPUOptimizedContents` set to NO
