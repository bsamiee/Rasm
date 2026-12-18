---
name: metal
description: "Use when writing or debugging Metal shaders and host code, covering binary layouts, GPU work, submission, framework interoperability, and performance"
---

# [METAL]

[REFERENCES]:
- [01]-[COMMAND_ENCODING](references/command-encoding.md): Argument tables, residency, barriers, submission, and GPU timing
- [02]-[PIPELINES](references/pipelines.md): Pipeline states, archives, reflection, and forward progress
- [03]-[TENSORS](references/tensors.md): Tensor kernels and machine learning passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPS, MPSGraph, MetalFX, Core Image, and SwiftUI shaders
- [05]-[GPU_WORK](references/gpu-work.md): GPU-generated work, scene queries, tile rendering, and sparse storage

Use `cpp:interoperability` for host language bindings and `cpp:testing` for GPU test oracles.

## [01]-[DEVICES_AND_FAMILIES]

Inherit a device from the encoder, drawable or input resources when joining a host's work. For an independent renderer, select the default or an enumerated device satisfying the requested operations. Check runtime availability of the API and gate the GPU features a specialized pipeline uses through the device's query or the Metal feature table. Paravirtual devices can expose a different family from the physical GPU.

| [INDEX] | [CAPABILITY]                                                              | [FAMILY]             |
| :-----: | :------------------------------------------------------------------------ | :------------------- |
|  [01]   | SIMD-group permute (`simd_broadcast`, `simd_shuffle`, `simd_is_first`)    | `MTLGPUFamilyApple6` |
|  [02]   | SIMD-group reduction (`simd_sum`, `simd_prefix_*`)                        | `MTLGPUFamilyApple7` |
|  [03]   | SIMD-group matrix (`simdgroup_float8x8`, `simdgroup_multiply_accumulate`) | `MTLGPUFamilyApple7` |
|  [04]   | `MTL4CommandQueue` and its encoders                                       | `MTLGPUFamilyMetal4` |

- Keep each capability requirement with the operation selecting its pipeline. Report unsupported requirements before admitting GPU work
- Prefer the feature-specific query where one exists (`supportsRaytracingFromRender`, `supportsMetal4FX:`)

## [02]-[SHARED_STRUCTURES]

Declare shared structures in one C-compatible header, compile its layout assertions on both sides, and import or generate host bindings from it.

```c
#pragma once
#include <Metal/MTLAccelerationStructureTypes.h>
#include <simd/simd.h>
#if defined(__METAL_VERSION__)
#include <metal_stdlib>
#else
#include <stdint.h>
#endif
typedef struct Record {
    MTLPackedFloat3 origin;
    float radius;
    simd_float4x4 transform;
#if defined(__METAL_VERSION__)
    const device float* weights;
    metal::texture2d<float> image;
#else
    uint64_t weights;
    uint64_t image;
#endif
    uint32_t flags;
    uint32_t reserved[3];
} Record;

static_assert(sizeof(Record) == 112 && alignof(Record) == 16);
static_assert(__builtin_offsetof(Record, transform) == 16 && __builtin_offsetof(Record, weights) == 80);
static_assert(__builtin_offsetof(Record, image) == 88 && __builtin_offsetof(Record, flags) == 96);
```

- `reserved` makes the record's tail padding explicit. Use `__builtin_offsetof` for assertions compiled by MSL
- For direct encoding with Tier 2 argument buffers, assign `buffer.gpuAddress` to `weights` and copy the bytes of `texture.gpuResourceID` to `image`
- Make both referenced resources resident

Metal scalar and vector layouts map to these host types:

| [INDEX] | [METAL]         | [SIZE] | [C_AND_SWIFT]        | [CSHARP]                      |
| :-----: | :-------------- | :----: | :------------------- | :---------------------------- |
|  [01]   | `packed_float3` |   12   | `MTLPackedFloat3`    | `Vector3`                     |
|  [02]   | `float3`        |   16   | `simd_float3`        | `Vector128<float>`            |
|  [03]   | `float4`        |   16   | `simd_float4`        | `Vector128<float>`            |
|  [04]   | `packed_float4` |   16   | `simd_packed_float4` | `Vector4`                     |
|  [05]   | `float3x3`      |   48   | `simd_float3x3`      | `Vector128<float>` per column |
|  [06]   | `bool`          |   1    | `bool`               | `byte`                        |

- Import the C declaration in Swift to preserve nested tail padding and array stride. Size and stride can differ in a native Swift record
- Generate C# records from the C header and compare unmanaged size, field offsets and stride with it. `Vector4` alone cannot enforce alignment
- Compare reflected binding alignment and size as well as type. `float3` and `packed_float3` reflect as the same logical type
- Bridge Objective-C objects as borrowed or owned host references. Bind GPU addresses and resource IDs from those objects to shader arguments
- Retain a native owner through asynchronous GPU use. A Swift borrow, managed pin or `GC.KeepAlive` covers only its own scope

## [03]-[SHADING_LANGUAGE]

Shading code is functional and expression-oriented, with transforms in value-returning functions and entry points performing resource reads, collectives, and writes. Use `[[stitchable]]` for functions that a stitching graph composes and `[[visible]]` for functions called through a `visible_function_table<Signature>`. Choose half precision where its range and rounding meet the error budget, then measure register pressure and occupancy.

Use generic references for library functions shared across mutable address spaces. Pass constant-buffer records by value to pure functions or use an explicit `constant T&` parameter. Use `const device T&` when a fast rejection test needs only the first few fields of a device record.

Protect error-free transformations from reassociation at the start of the function body. TwoSum returns the rounded sum and its rounding error under round-to-nearest arithmetic with no overflow or flushing of subnormals.

```metal
static inline auto two_sum(const float a, const float b) -> float2 {
#pragma METAL fp math_mode(safe)
    const float sum = a + b;
    const float delta = sum - a;
    return float2(sum, (a - (sum - delta)) + (b - delta));
}
```

- Recover a product's rounding error with `fma(a, b, -product)` after `product = a * b` rounds to the working precision

Threads of different threadgroups exchange memory through `coherent(device)` and a release-acquire pair naming its `mem_flags`:

```metal
[[kernel]] void exchange(coherent(device) device atomic_uint* ready [[buffer(0)]],
                         coherent(device) device uint* slots [[buffer(1)]],
                         device uint* observed [[buffer(2)]],
                         constant uint& round [[buffer(3)]],
                         uint index [[thread_position_in_grid]],
                         uint count [[threads_per_grid]]) {
    const uint peer = count - 1U - index;
    slots[index] = index;
    atomic_store_explicit(&ready[index], round, memory_order_release, mem_flags::mem_device);
    observed[index] = atomic_load_explicit(&ready[peer], memory_order_acquire, mem_flags::mem_device) == round ? slots[peer] : ~0U;
}
```

- Dispatch an exact 1D grid, initialize flags to a value distinct from `round`, and finish prior readers and writers before reusing storage
- Return `~0U` if an acquire load sees an unpublished flag
- Use `?:` to read `slots[peer]` only after observing publication. `select` evaluates its arguments eagerly
- Use `coherent(device)` for buffers and `memory_coherence_device` for textures when synchronizing access across threadgroups
- Release and acquire operations fail to compile without `mem_flags`
- `access::read_write` textures take `image.fence()` between one thread's write and its next read of the same texel

For a small stencil, fold over static tap offsets and let the sampler extend the edge. Dispatch one thread per destination texel across a destination that has the source dimensions and separate storage.

```metal
template <int... Tap>
static inline auto binomial(const texture2d<half, access::read> image, const int2 p, integer_sequence<int, Tap...>) -> half4 {
    constexpr sampler edge(coord::pixel, address::clamp_to_edge);
    const auto weighted = [&](const int tap) {
        const int2 offset(tap % 3 - 1, tap / 3 - 1);
        const int2 weight = 2 - abs(offset);
        return float4(image.read(edge, p, offset)) * float(weight.x * weight.y);
    };
    return half4((... + weighted(Tap)) * (1.0F / 16.0F));
}

[[kernel]] void
blur(texture2d<half, access::read> source [[texture(0)]], texture2d<half, access::write> target [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    target.write(binomial(source, int2(p), make_integer_sequence<int, 9>{}), p);
}
```

Partitions reserve a contiguous range per SIMD-group at each end of the output, so every thread writes once. Initialize both counters to zero, size the output to the exact 1D grid, and synchronize before consuming the result. The order of SIMD-group reservations is unspecified.

```metal
[[kernel]] void partition_live(const device float4* items [[buffer(0)]],
                               device float4* partitioned [[buffer(1)]],
                               device atomic_uint* ends [[buffer(2)]],
                               uint index [[thread_position_in_grid]],
                               uint count [[threads_per_grid]]) {
    const float4 item = items[index];
    const bool kept = item.w > 0.0F;
    const uint2 sides = uint2(uint(kept), uint(!kept));
    const uint2 totals = simd_sum(sides);
    const uint2 ranks = simd_prefix_exclusive_sum(sides);
    const uint2 starts = simd_broadcast_first(simd_is_first() ? uint2(atomic_fetch_add_explicit(&ends[0], totals.x, memory_order_relaxed),
                                                                      atomic_fetch_add_explicit(&ends[1], totals.y, memory_order_relaxed))
                                                              : uint2(0U));
    partitioned[kept ? starts.x + ranks.x : count - 1U - (starts.y + ranks.y)] = item;
}
```

- Whole-group collectives run before divergent branches; reductions inside a branch include active lanes alone
- `threads_per_simdgroup` stays full in a partial SIMD-group, where `simd_sum(1U)` counts the threads that run
- Choose dimensions from the pipeline's required group shape, execution width and thread count, and the device's per-axis and scratch limits
- Use `dispatchThreads:threadsPerThreadgroup:` for exact grids on devices supporting nonuniform groups
- Allocate dynamic scratch with `setThreadgroupMemoryLength:atIndex:` in multiples of 16 bytes
- For fixed-width cooperation, pad the grid with neutral lanes. For partial tiles, stride by the active group shape and keep barrier participation uniform
- Lanes waiting on a lock can stall its holder. Prefer separate dispatches with barriers over cross-group spinning

On GPUs supporting framebuffer fetch, read a render attachment at the current fragment with `[[color(N)]]`:

```metal
[[fragment]] auto composite(const half4 base [[color(0)]], const half4 overlay [[color(1)]]) -> half4 { return overlay + base * (1.0h - overlay.a); }
```

## [04]-[COMPILATION_AND_ANALYSIS]

Compile and analyze under the same language, target, include, and math flags. Run a separate syntax check because `--analyze` suppresses compiler warnings.

```bash
xcrun -sdk macosx metal --config "$metal_config" -fsyntax-only "$shader"
xcrun -sdk macosx metal --config "$metal_config" --analyze --analyzer-output text "$shader"
xcrun -sdk macosx metal --config "$metal_config" -gline-tables-only "$shader" -o "$metallib"
```

- Use `<CFGDIR>` in a config path relative to the config file. Compile runtime source offline with options matching its `MTLCompileOptions`
- Use `static inline` for unexported functions. Inspect AIR with `-S -emit-llvm` for surviving self-calls in runtime folds

Inspect target GPU code with `metal-tt`. Compare the same specialization and architecture, and measure execution time separately.

```bash
jq -n --arg path "$metallib" --arg function "alias:lib#$kernel" \
  '{libraries: {paths: [{label: "lib", path: $path}]}, pipelines: {compute_pipelines: [{compute_function: $function}]}}' > "$kernel.mtlp-json"
xcrun metal-tt -arch "${ xcrun metal-arch;}" "${kernel}.mtlp-json" -o "${kernel}.gpu"
xcrun metal-objdump -h -s --section=__compute "$kernel.gpu"
```

- Inspect the lowered code before moving uniform arithmetic to the host. GPU translation can lift it into a constant program

Math mode flags (`-fmetal-math-mode`, `MTLCompileOptions.mathMode`) permit these transformations:

| [INDEX] | [PROPERTY]                         | [FAST]                    | [RELAXED]                 | [SAFE]                     |
| :-----: | :--------------------------------- | :------------------------ | :------------------------ | :------------------------- |
|  [01]   | NaN or infinity inputs and outputs | Undefined                 | Preserved                 | Preserved                  |
|  [02]   | Reassociation of compensated sums  | Allowed                   | Allowed                   | Forbidden                  |
|  [03]   | Contraction of `a * b + c`         | Allowed across statements | Allowed across statements | Allowed within expressions |

- `-fmetal-math-fp32-functions=precise` (`MTLMathFloatingPointFunctionsPrecise`) selects precise FP32 `metal::` functions independently of math mode
- `#pragma METAL fp math_mode(<mode>)` changes arithmetic in its scope. Called functions retain their settings
- Select FP32 functions independently through the compiler option, or choose `fast::` and `precise::` at the call site
- Derive the offline compiler target and runtime compile options from the same deployment settings
- Use `#pragma METAL fp contract(off)` when separate rounding is required within an expression
- Choose `metal::fast::` per call when its input domain, special values, and error meet the numerical contract
- Use `precise::atan2` near zero, `sinpi`/`cospi`/`tanpi` for half turns, and `copysign(powr(abs(x), 1.0F / 3.0F), x)` where `metal::cbrt` is absent

## [05]-[COMMAND_QUEUES]

| [INDEX] | [WORK]                                                          | [QUEUE]            |
| :-----: | :-------------------------------------------------------------- | :----------------- |
|  [01]   | Own compute and render passes, tensors, machine learning passes | `MTL4CommandQueue` |
|  [02]   | Framework work requiring `MTLCommandBuffer`                    | `MTLCommandQueue`  |

- Order cross-queue dependencies with an `MTLSharedEvent`. On `MTL4CommandQueue`, place `signalEvent:value:` and `waitForEvent:value:` between commits
- Retain resources and keep their allocations resident until `MTL4CommandQueue` work completes
- Encode barriers or fences for conflicting accesses within an `MTL4CommandQueue`

## [06]-[VALIDATION]

Run shader tests under both validation layers, then without them:

```bash
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
    MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 "$program"
```

- API Validation checks host encoding, including invalid bindings and launch dimensions
- Shader Validation instruments out-of-bounds accesses and use of nonresident resources
- Line tables map Shader Validation reports to source. Shader Validation zero-fills invalid reads and drops writes by default
- Ordering errors, partial-group mistakes, and NaN propagation can survive both validation layers
- `MTL_HUD_ENABLED=1` displays runtime GPU metrics during interactive profiling

## [07]-[CAPTURES_AND_LOGGING]

Launch with `MTL_CAPTURE_ENABLED=1` for a headless capture. To capture from code, create the device before checking `supportsDestination:`. Start capture with an `MTLCaptureDescriptor` targeting a `.gputrace` URL, submit and wait for the captured work, then call `stopCapture`. To capture an existing process, choose a boundary with `gpucapture boundaries --pid "$pid"`.

```bash
xcrun gpucapture start --pid "$pid" --boundary "$boundary" --output "$trace"
xcrun gpudebug --oneshot -q -t "$trace" -c "go commands/cb0/ce0/disp0" -c "fetch compute/buf[0] --out \"$dump\""
```

- For kernel `os_log_default` logging, compile with `-fmetal-enable-logging` and attach an `MTLLogState` with a handler to `MTL4CommandBufferOptions`
