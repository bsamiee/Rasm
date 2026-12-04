---
name: metal
description: "Use when writing, reviewing, compiling, or measuring Metal Shading Language or host code running it, covering validation, math modes, memory order, structure layout, pipeline states, Metal 4, tensors, MPSGraph, MetalFX, captures, and GPU timestamps"
---

# [METAL]

Metal completes a command buffer with a nil error after a kernel read past its buffer, ran no thread, or reached memory that was not resident. Output compared with expected values under both validation layers proves a kernel, `status` and `error` prove nothing.

[REFERENCES]:
- [01]-[METAL_4](references/metal-4.md): Metal 4 command encoding
- [02]-[PIPELINES](references/pipelines.md): Pipeline states
- [03]-[TENSORS](references/tensors.md): Tensor operations and machine learning passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPSGraph, MetalFX, and Core Image
- [05]-[MEASUREMENT](references/measurement.md): Timestamps, memory, and captures

## [01]-[VALIDATION]

API Validation and Shader Validation each find what the other misses, and read their variables at first device creation (`man MetalValidation`):
1. Compile with `-gline-tables-only`, so a fault names `<file>:<line>:<column>`, and label buffers, encoders, and pipeline states
2. Run `MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 <program>`
3. Add `MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1` in a test run, which turns its first fault into exit 134
4. Repeat a run over output with expected values for each row no layer reports, as a missing barrier passes some runs

- Shader Validation writes to the unified log alone without `MTL_SHADER_VALIDATION_REPORT_TO_STDERR`
- `MTLCommandBuffer.logs` returns its messages in process, which Metal 4 has no counterpart for
- Nonresident memory reads correctly where another allocation kept it resident, so a passing run proves no residency
- `MTL_SHADER_VALIDATION_NAN_INF` checks vertex outputs alone, so no layer reports NaN from a compute kernel
- Work over a system time limit fails with `MTLCommandBufferErrorTimeout` or `MTL4CommandQueueErrorTimeout`, and no header states that limit

| [INDEX] | [DEFECT]                                                           | [RESULT]           | [REPORTED_BY]     |
| :-----: | :----------------------------------------------------------------- | :----------------- | :---------------- |
|  [01]   | Buffer access out of bounds or through a null GPU address          | Read 0, lost write | Shader Validation |
|  [02]   | Nonresident resource reached through a GPU address or structure    | Right value, or 0  | Shader Validation |
|  [03]   | Buffer binding or threadgroup memory length unset                  | Wrong values       | API Validation    |
|  [04]   | `threadsPerThreadgroup` above a pipeline state's maximum           | No thread runs     | API Validation    |
|  [05]   | Grid past 65535 over a `ushort` position                           | Repeated positions | API Validation    |
|  [06]   | Required function constant unset                                   | Constant of 0      | API Validation    |
|  [07]   | Call through a function table entry of an unlinked function        | Undefined value    | None              |
|  [08]   | Same buffer bound at different indices of a kernel                 | Stale reads        | None              |
|  [09]   | Texture read after write without `fence()`                         | Old texel          | None              |
|  [10]   | Barrier missing between dependent Metal 4 or concurrent dispatches | Any share stale    | None              |
|  [11]   | Relaxed atomic flag publishing other memory                        | Stale reads        | None              |

## [02]-[COMPILATION]

```bash
xcrun -sdk macosx metal -std=metal4.1 -mmacosx-version-min=27.0 -Werror -Weverything -Wno-c++98-compat -Wno-padded \
    -gline-tables-only <name>.metal -o <name>.metallib
```

- `-sdk macosx` keeps `/usr/local/include` off the search path, where `xcrun metal` alone raises `-Wpoison-system-directories`
- Helper functions are `static` or `inline`, as `-Wmissing-prototypes` reports every other one
- `newLibraryWithSource:options:error:` returns no warning beside a library, so sources compiled at run time are also compiled offline in a check
- `MTLCompileOptions` defaults to fast math and the newest language version of its device's system, so both are set

Math modes decide which expressions survive, and `mathMode`, `mathFloatingPointFunctions`, and these flags default to fast:

| [INDEX] | [EXPRESSION]                      | [FAST]       | [RELAXED]    | [SAFE]                              |
| :-----: | :-------------------------------- | :----------- | :----------- | :---------------------------------- |
|  [01]   | `isnan(x)`, `isinf`, `isfinite`   | Holds        | Holds        | Holds                               |
|  [02]   | `x != x`                          | False        | False        | Holds                               |
|  [03]   | Compensated sum `a + (b - a) - b` | 0            | 0            | Holds                               |
|  [04]   | `sin(x)`, `exp(x)`                | Fast variant | Fast variant | Fast variant without the flag below |
|  [05]   | `a * b + c` in one statement      | Fused        | Fused        | Fused without the pragma below      |

- `-fmetal-math-fp32-functions=precise` selects precise math functions, which `-fmetal-math-mode=safe` leaves fast
- `#pragma METAL fp contract(off)` or `-ffp-contract=off` stops fusing, which an error term (`a * b - product`) needs
- `#pragma METAL fp math_mode(safe)` inside a function's braces holds one function to safe math
- NaN tests use `isnan`, as `x != x` compiles away without a warning

Loops without a proven exit fall under C++ forward progress, and no warning marks either case:
- Loop with no side effect and an unknown exit -> deleted
- Reachable `for (;;) {}` -> whole kernel compiles to `unreachable`

## [03]-[SHADING_LANGUAGE]

Threads publish memory to each other through a release store and an acquire load that name the memory, order before flags:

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

- `memory_order_relaxed` orders nothing else, with `coherent(device)` or without it, and fits counters read after a barrier between dispatches
- Acquire and release without `mem_flags` fail to compile, and flags name every address space the published data sits in
- `device` memory is coherent within a threadgroup by default, so data crossing threadgroups takes `coherent(device)`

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

Kernel arguments and grids:
- Compiler assumes buffer arguments never overlap, so one buffer reached twice passes once, and pointers inside an argument buffer can overlap
- `dispatchThreads:` ends in partial threadgroups, where `threads_per_threadgroup` shrinks and `dispatch_threads_per_threadgroup` stays
- `threads_per_simdgroup` stays full in a partial SIMD-group, so a mean divides by `simd_sum(1u)`
- Grid positions are `uint`, as API Validation alone reports a `ushort` grid past 65535

## [04]-[STRUCTURES]

Structures crossing to a host sit in one header that Metal, C, C++, and Swift compilers read. `MTLAccelerationStructureTypes.h` declares `MTLPackedFloat3` in each, `simd/simd.h` compiles as Metal Shading Language, and `__builtin_offsetof` works where `offsetof` is undeclared:

```c
#pragma once

#include <Metal/MTLAccelerationStructureTypes.h>
#include <simd/simd.h>

#ifdef __METAL_VERSION__
typedef device const float* Weights;
typedef metal::texture2d<float> Image;
#else
typedef uint64_t Weights;
typedef uint64_t Image;
#endif

typedef struct Record {
    MTLPackedFloat3 origin;
    float radius;
    simd_float4x4 transform;
    Weights weights;
    Image image;
} Record;

#ifdef __cplusplus
static_assert(sizeof(Record) == 96 && __builtin_offsetof(Record, transform) == 16 && __builtin_offsetof(Record, image) == 88, "layout");
#endif
```

Hosts write `gpuAddress` and `gpuResourceID._impl` into pointer and texture members, with no `MTLArgumentEncoder`.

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
- Hosts that import no C header compare their layout with pipeline reflection

## [05]-[COMMAND_MODELS]

Each kind of work names its queue:

| [INDEX] | [WORK]                                                             | [QUEUE]            |
| :-----: | :----------------------------------------------------------------- | :----------------- |
|  [01]   | Own compute and render passes, tensors, machine learning passes    | `MTL4CommandQueue` |
|  [02]   | Core Image, MPS image kernels, MPSGraph encoded among other passes | `MTLCommandQueue`  |
|  [03]   | MPSGraph run whole, MPS `NDArray` kernels, MetalFX                 | Either             |

- `MTLSharedEvent` alone orders work of different queues over a resource, hazard-tracked or not, as commit order leaves stale reads
- Metal 4 command buffers retain no resource and track no hazard, whatever a resource's `hazardTrackingMode` is
