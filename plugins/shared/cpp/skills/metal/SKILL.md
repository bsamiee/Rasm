---
name: metal
description: "Use when writing, reviewing, or debugging Metal Shading Language kernels or host code encoding them, covering validation layers, captures, shader logging, compiler flags, math modes, memory order, threadgroup memory, SIMD-group functions, structures shared with a host, command queues, Metal 4 encoding, pipeline states, archives, tensors, machine learning passes, MPS, MPSGraph, MetalFX, and Core Image kernels"
---

# [METAL]

Metal completes a command buffer with a nil error after a kernel read past its buffer, ran no thread, or reached memory that was not resident. Output compared with expected values under both validation layers proves a kernel, and a status or error proves nothing.

[REFERENCES]:
- [01]-[METAL_4](references/metal-4.md): Metal 4 command encoding
- [02]-[PIPELINES](references/pipelines.md): Pipeline states, archives, and reflection
- [03]-[TENSORS](references/tensors.md): Tensor operations and machine learning passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPS, MPSGraph, MetalFX, and Core Image

Use `cpp:interoperability` for C interfaces and language bindings, and `cpp:debugging` for a defect in host code.

## [01]-[VALIDATION]

API Validation and Shader Validation each report defects the other misses:
1. Compile with `-gline-tables-only`, so a Shader Validation report names `<file>:<line>:<column>` of its fault
2. Run `MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 <program>`
3. Add `MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1` in a test run, which ends its process with exit 134 at the first report
4. Run again without validation and compare output with expected values, repeated, for each row no layer reports

- Shader Validation prints nothing to stderr without `MTL_SHADER_VALIDATION_REPORT_TO_STDERR`
- Shader Validation reads 0 at a fault and drops a faulting write, so output under it differs from output without it
- `MTL_SHADER_VALIDATION_NAN_INF` checks vertex outputs alone, and no layer reports NaN from a compute kernel

| [INDEX] | [DEFECT]                                                   | [WITHOUT_VALIDATION]         | [REPORTED_BY]     |
| :-----: | :--------------------------------------------------------- | :--------------------------- | :---------------- |
|  [01]   | Buffer access past its end, inside mapped memory           | Neighbor read or overwritten | Shader Validation |
|  [02]   | Buffer access past mapped memory or through a null address | Read 0, lost write           | Shader Validation |
|  [03]   | Nonresident buffer, texture, or tensor                     | Right value, 0, or GPU fault | Shader Validation |
|  [04]   | Buffer binding or threadgroup memory length unset          | Null or zero-length memory   | Both              |
|  [05]   | `threadsPerThreadgroup` above a pipeline state's maximum   | No thread runs               | API Validation    |
|  [06]   | Grid past 65535 over a `ushort` position                   | Positions wrap               | API Validation    |
|  [07]   | Required function constant unset                           | Constant reads 0             | API Validation    |
|  [08]   | Same buffer bound at more than one index of a kernel       | Stale reads                  | None              |
|  [09]   | Texture read after write without `fence()`                 | Old texel                    | None              |
|  [10]   | Barrier missing between dependent dispatches               | Any share stale              | None              |
|  [11]   | Relaxed atomic flag publishing other memory                | Stale reads                  | None              |
|  [12]   | SIMD-group function called inside a branch                 | Reduces active threads alone | None              |
|  [13]   | Tile loaded by thread position in a partial threadgroup    | Unloaded threadgroup memory  | None              |
|  [14]   | `execution_simdgroups<N>` run by fewer SIMD-groups         | Wrong products               | None              |

## [02]-[CAPTURES]

Captures of a command-line program need no Xcode:
1. Launch with `MTL_CAPTURE_ENABLED=1`
2. Create a device before the first `MTLCaptureManager` call, as `supportsDestination:MTLCaptureDestinationGPUTraceDocument` answers NO otherwise
3. Start an `MTLCaptureDescriptor` with `outputURL` set to a `.gputrace` path, and stop it after the work completes
4. Read a buffer: `gpudebug --oneshot -q -t <trace> -c "go commands/cb0/ce0/disp0" -c "fetch compute/buf[0] --out <file>.bin"`

- `gpudebug` writes a fetch without `--out` to a shared folder of `$TMPDIR`, and `--oneshot` ignores `-o`

## [03]-[SHADER_LOGGING]

`os_log_default` messages of a kernel reach a host only where both hold:
- Library compiled with `-fmetal-enable-logging`, as without it every log call compiles away in silence
- `MTLLogState` from `newLogStateWithDescriptor:error:`, given `addLogHandler:`, set as `logState` of `MTLCommandBufferDescriptor` or `MTL4CommandBufferOptions`

## [04]-[COMPILATION]

```bash
xcrun -sdk macosx metal -std=metal4.1 -mmacosx-version-min=27.0 -Werror -Weverything -Wno-c++98-compat -Wno-padded \
    -gline-tables-only <name>.metal -o <name>.metallib
```

- `-sdk macosx` keeps `/usr/local/include` off the search path, where `xcrun metal` alone raises `-Wpoison-system-directories`
- Kernels take the `[[kernel]]` attribute, as `-Wdeprecated` reports the `kernel` keyword
- Helper functions are `static` or `inline`, as `-Wmissing-prototypes` reports every other one
- `newLibraryWithSource:options:error:` returns a nil error over source with warnings, so a check compiles run-time sources offline too
- Host sources take `-Weverything -Wno-padded`, with `-Wno-c++98-compat-pedantic` in C++ and `-Wno-pre-c23-compat` in C, as `nil`, `bool`, and `static_assert` raise compatibility warnings

Math modes decide which expressions survive. `MTLCompileOptions.mathMode`, `mathFloatingPointFunctions`, and the compiler flags default to fast:

| [INDEX] | [EXPRESSION]                      | [FAST]       | [RELAXED]    | [SAFE]                              |
| :-----: | :-------------------------------- | :----------- | :----------- | :---------------------------------- |
|  [01]   | `isnan(x)`, `isinf`, `isfinite`   | Holds        | Holds        | Holds                               |
|  [02]   | `x != x`                          | False        | Either       | Holds                               |
|  [03]   | Compensated sum `a + (b - a) - b` | 0            | 0            | Holds                               |
|  [04]   | `sin(x)`, `exp(x)`                | Fast variant | Fast variant | Fast variant without the flag below |
|  [05]   | `a * b + c` in one statement      | Fused        | Fused        | Fused without the pragma below      |

- `-fmetal-math-fp32-functions=precise` or `MTLMathFloatingPointFunctionsPrecise` selects precise functions, which safe mode leaves fast
- `#pragma METAL fp contract(off)` or `-ffp-contract=off` stops fusing, which an error term (`a * b - product`) needs
- `#pragma METAL fp math_mode(safe)` inside a function's braces holds one function to safe math in a fast library

Loops fall under C++ forward progress, and no warning marks a case:
- Loop with no side effect and an unknown exit -> deleted
- Spin on a load other than an atomic or `volatile` one -> one load
- Reachable `for (;;) {}` -> whole kernel compiles to `unreachable`

## [05]-[SHADING_LANGUAGE]

Threads publish memory to each other through a release store and an acquire load that name the memory:

```metal
#include <metal_stdlib>

using namespace metal;

struct Slot {
    uint value;
    atomic_uint ready;
};

[[kernel]] void publish(
    coherent(device) device Slot* slots [[buffer(0)]],
    constant uint& round [[buffer(1)]],
    uint index [[thread_position_in_grid]]
)
{
    slots[index].value = round;
    atomic_store_explicit(&slots[index].ready, round, memory_order_release, mem_flags::mem_device);
}

[[kernel]] void consume(
    coherent(device) device Slot* slots [[buffer(0)]],
    constant uint& round [[buffer(1)]],
    device uint* seen [[buffer(2)]],
    uint index [[thread_position_in_grid]]
)
{
    if (atomic_load_explicit(&slots[index].ready, memory_order_acquire, mem_flags::mem_device) == round) {
        seen[index] = slots[index].value;
    }
}
```

- `memory_order_relaxed` orders no other memory, with `coherent(device)` or without it, and fits counters read after a barrier
- Release and acquire without `mem_flags` fail to compile, and the flags name each address space published data sits in
- `device` memory is coherent within a threadgroup alone unless declared `coherent(device)`

Textures bound `access::read_write` return a thread's own write to its later read only after `fence()`:

```metal
#include <metal_stdlib>

using namespace metal;

[[kernel]] void accumulate(texture2d<float, access::read_write> image [[texture(0)]], uint2 position [[thread_position_in_grid]])
{
    image.write(float4(1.0f), position);
    image.fence();
    image.write(image.read(position) + 1.0f, position);
}
```

`dispatchThreads:` ends a grid in partial threadgroups that launch no thread past the grid, where `threads_per_threadgroup` shrinks and `dispatch_threads_per_threadgroup` stays. Tiles in threadgroup memory load in a loop strided by `threads_per_threadgroup`, as a load assigned by thread position leaves a partial threadgroup's halo unloaded:

```metal
#include <metal_stdlib>

using namespace metal;

constexpr constant uint side = 16;
constexpr constant uint width = 3;
constexpr constant uint span = side + width - 1;

[[kernel]] void blur(
    texture2d<float, access::read> source [[texture(0)]],
    texture2d<float, access::write> destination [[texture(1)]],
    uint2 position [[thread_position_in_grid]],
    uint2 group [[threadgroup_position_in_grid]],
    uint2 local [[thread_position_in_threadgroup]],
    uint2 threads [[threads_per_threadgroup]]
)
{
    threadgroup float tile[span][span];
    const int2 last = int2(int(source.get_width()), int(source.get_height())) - 1;
    const int2 origin = int2(group * side) - int(width / 2);
    for (uint y = local.y; y < span; y += threads.y) {
        for (uint x = local.x; x < span; x += threads.x) {
            tile[y][x] = source.read(uint2(clamp(origin + int2(int(x), int(y)), int2(0), last))).r;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float sum = 0.0f;
    for (uint y = 0; y < width; ++y) {
        for (uint x = 0; x < width; ++x) {
            sum += tile[local.y + y][local.x + x];
        }
    }
    destination.write(float4(sum / float(width * width)), position);
}
```

SIMD-group functions reduce over active threads alone, so they run before a branch narrows the group, and `threads_per_simdgroup` stays full in a partial SIMD-group:

```metal
#include <metal_stdlib>

using namespace metal;

[[kernel]] void mean(
    device const float* values [[buffer(0)]],
    device float* means [[buffer(1)]],
    uint index [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint width [[threads_per_simdgroup]]
)
{
    const float sum = simd_sum(values[index]);
    const uint active = simd_sum(1u);
    if (lane == 0) {
        means[index / width] = sum / float(active);
    }
}
```

- Compiler marks buffer arguments as never overlapping, so one buffer bound at more than one index reads stale values
- Grid positions are `uint`, as API Validation alone reports a `ushort` grid past 65535

## [06]-[STRUCTURES]

Structures crossing to a host sit in one header that Metal, C, C++, and Swift compilers read. `MTLAccelerationStructureTypes.h` declares `MTLPackedFloat3` in each, `simd/simd.h` compiles as Metal Shading Language, and Metal defines `__cplusplus`:

```c
#pragma once

#include <Metal/MTLAccelerationStructureTypes.h>
#include <simd/simd.h>

#ifdef __METAL_VERSION__
typedef device const float* Weights;
typedef metal::texture2d<float> Image;
#else
#include <stdbool.h>
typedef uint64_t Weights;
typedef uint64_t Image;
#endif

typedef struct Record {
    MTLPackedFloat3 origin;
    float radius;
    simd_float4x4 transform;
    Weights weights;
    Image image;
    bool visible;
} Record;

#ifdef __cplusplus
static_assert(sizeof(Record) == 112 && __builtin_offsetof(Record, transform) == 16 && __builtin_offsetof(Record, visible) == 96, "layout");
#endif
```

- Hosts write `gpuAddress` and `gpuResourceID._impl` into pointer and texture members, with no `MTLArgumentEncoder`, and make each target resident
- `stdbool.h` stays outside Metal, which has no such header, and Swift's importer refuses `bool` without it
- `offsetof` is undeclared in Metal, where `__builtin_offsetof` compiles

| [INDEX] | [METAL]         | [SIZE] | [C_AND_SWIFT]        | [CSHARP]                      |
| :-----: | :-------------- | :----: | :------------------- | :---------------------------- |
|  [01]   | `packed_float3` |   12   | `MTLPackedFloat3`    | `Vector3`                     |
|  [02]   | `float3`        |   16   | `simd_float3`        | `Vector128<float>`            |
|  [03]   | `float4`        |   16   | `simd_float4`        | `Vector128<float>`            |
|  [04]   | `packed_float4` |   16   | `simd_packed_float4` | `Vector4`                     |
|  [05]   | `float3x3`      |   48   | `simd_float3x3`      | `Vector128<float>` per column |
|  [06]   | `bool`          |   1    | `bool`               | `byte`                        |

- Swift places a member after a nested structure at the nested `size`, C and Metal at its `stride`, so Swift imports the C structure
- C# `Vector4` and `Matrix4x4` align to 4 and `Vector128<float>` to 16, so a `float4` member after a scalar takes `Vector128<float>`
- C# layout is read through `sizeof` and field addresses, as `Marshal.SizeOf` and `Marshal.OffsetOf` describe the marshaled form

## [07]-[COMMAND_QUEUES]

Each kind of work names its queue, from the methods each framework declares:

| [INDEX] | [WORK]                                                             | [QUEUE]            |
| :-----: | :----------------------------------------------------------------- | :----------------- |
|  [01]   | Own compute and render passes, tensors, machine learning passes    | `MTL4CommandQueue` |
|  [02]   | Core Image, MPS image kernels, MPSGraph encoded among other passes | `MTLCommandQueue`  |
|  [03]   | MPSGraph run whole, MPS `NDArray` kernels, MetalFX                 | Either             |

- `MTLSharedEvent` alone orders work of different queues over a resource, hazard-tracked or not, as commit order leaves stale reads
- Metal 4 command buffers retain no resource and track no hazard, whatever a resource's `hazardTrackingMode` is
