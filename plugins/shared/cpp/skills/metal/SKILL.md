---
name: metal
description: "Use when writing, reviewing, profiling, or debugging Metal shaders and host code, including visual effects, sampling, GPU families, shared layouts, dispatch, synchronization, residency, compilation, tensors, and framework interop"
---

# [METAL]

[REFERENCES]:
- [01]-[COMMAND_ENCODING](references/command-encoding.md): Argument tables, residency, barriers, submission, and GPU timing
- [02]-[PIPELINES](references/pipelines.md): Pipeline states, archives, reflection, and forward progress
- [03]-[TENSORS](references/tensors.md): Tensor kernels and machine learning passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPS, MPSGraph, MetalFX, Core Image, and SwiftUI shaders
- [05]-[APPEARANCE](references/appearance.md): Effect controls, distributions, filter support, lighting, color, and motion

Use `cpp:interoperability` for host language bindings and `cpp:testing` for GPU test oracles.

## [01]-[DEVICES_AND_FAMILIES]

Use the device the caller supplies, and create queues, libraries, and resources on it. Command-line hosts without one call `MTLCreateSystemDefaultDevice()` and report nil as a missing device:
- `MTLCreateSystemDefaultDevice()` needs CoreGraphics linked into the process
- `-dead_strip_dylibs` drops CoreGraphics from a host using none of its symbols, and `-needed_framework CoreGraphics` keeps it
- Pass the framework path from `find_library` to CMake's `$<LINK_LIBRARY:NEEDED_FRAMEWORK,...>` when links require targets or absolute paths

Gate each kernel on the family Apple's Metal Feature Set Tables assign its functions, through `supportsFamily:` and never a device name. Paravirtual GPUs of virtual machines can report families below Apple7 and no Metal3, and the macOS 27 SDK deprecates `MTLGPUFamilyMac2` and the `MTLGPUFamilyCommon` cases:

| [INDEX] | [CAPABILITY]                                                              | [FAMILY]             |
| :-----: | :------------------------------------------------------------------------ | :------------------- |
|  [01]   | SIMD-group permute (`simd_broadcast`, `simd_shuffle`, `simd_is_first`)    | `MTLGPUFamilyApple6` |
|  [02]   | SIMD-group reduction (`simd_sum`, `simd_prefix_*`)                        | `MTLGPUFamilyApple7` |
|  [03]   | SIMD-group matrix (`simdgroup_float8x8`, `simdgroup_multiply_accumulate`) | `MTLGPUFamilyApple7` |
|  [04]   | `MTL4CommandQueue` and its encoders                                       | `MTLGPUFamilyMetal4` |

- Kernels keep the SIMD-group functions their algorithm needs, and hosts refuse a device below its family as unsupported in place of a fallback kernel
- Capabilities with a query of their own gate through it (`supportsRaytracing`, `supportsMetal4FX:`, `oidn::isMetalDeviceSupported(device)`)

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
- Aligned vector fields take a type holding its own alignment, as a binding generator can drop `alignas` on a field and shift every later offset
- For direct encoding with Tier 2 argument buffers, assign `buffer.gpuAddress` to `weights` and copy the bytes of `texture.gpuResourceID` to `image`
- Make both referenced resources resident
- Assertions hold on each side apart, so a library loaded beside its host carries a digest of its headers, compared before the first pipeline

Metal scalar and vector layouts map to these host types:

| [INDEX] | [METAL]         | [SIZE] | [C_AND_SWIFT]        | [CSHARP]                      |
| :-----: | :-------------- | :----: | :------------------- | :---------------------------- |
|  [01]   | `float2`        |   8    | `simd_float2`        | `Vector64<float>`             |
|  [02]   | `packed_float3` |   12   | `MTLPackedFloat3`    | `Vector3`                     |
|  [03]   | `float3`        |   16   | `simd_float3`        | `Vector128<float>`            |
|  [04]   | `float4`        |   16   | `simd_float4`        | `Vector128<float>`            |
|  [05]   | `packed_float4` |   16   | `simd_packed_float4` | `Vector4`                     |
|  [06]   | `float3x3`      |   48   | `simd_float3x3`      | `Vector128<float>` per column |
|  [07]   | `bool`          |   1    | `bool`               | `byte`                        |

- Native Swift structs can reuse a nested struct's tail padding. Import the C declaration to preserve its layout
- `Vector2` and `Vector4` can misalign a C# field that expects `float2` or `float4`

## [03]-[SHADING_LANGUAGE]

Shading code is functional and expression-oriented, with transforms in value-returning functions and entry points performing resource reads, collectives, and writes. Use `[[stitchable]]` for functions that a stitching graph composes and `[[visible]]` for functions called through a `visible_function_table<Signature>`. Choose half precision where its range and rounding meet the error budget, then measure register pressure and occupancy.

Unqualified pointers and references can address `thread`, `threadgroup`, or `device` storage. Read a uniform record through `constant T&` and pass the values a transform uses. Keep large per-element records behind `const device T&` when a rejection test reads few fields.

Choose the representation by what varies. A slider changes a uniform. Stable element identity selects its random draws. A coverage map changes a field across the image. A function constant can remove a resource binding or specialize a finite algorithm choice. Keep the function constant and its binding layout together when constructing the pipeline.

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

Loops stand in one fold over a step type, which holds the most steps it takes whatever a buffer says, as a command that never ends keeps every window of the Mac from drawing:

```metal
template <uint Most>
struct Steps {
    uint count = Most;

    constexpr Steps() = default;
    explicit constexpr Steps(const uint wanted) : count(wanted < Most ? wanted : Most) {}
};

template <uint Most, typename State, typename Step>
static inline auto fold(const Steps<Most> steps, const State start, const Step step) -> State {
    State state = start;
    for (uint index = 0U; index < steps.count; ++index) { state = step(index, state); }
    return state;
}

static inline auto coverage(const device float* const samples, const uint count) -> float {
    return fold(Steps<256U>(count), 0.0F, [&](const uint index, const float sum) { return sum + samples[index]; });
}
```

- Counts from a buffer, texture, or function constant enter through `Steps<Most>(count)`, as a record at a wrong offset holds billions
- `subsat(end, first)` stops at 0, where `end - first` and `count - 1U` wrap near 2³² for an empty or reversed range
- Limits of nested loops multiply with each other and the thread count, so their product decides each one
- Loops ending on a state (`while (t < far)`) take a limit as well, as `t += 1` stops moving a `half` at 2¹¹ and a `float` at 2²⁴
- Endless loops are undefined in MSL, so the compiler can delete one and the bounds checks around it

Metal 4.1 sampler reads limit each offset component to `-8...7`. Add wider displacements to the signed coordinate before calling `read`, as in `image.read(edge, first + int2(tap))`. For a small stencil, fold over static tap offsets and let the sampler extend the edge. Dispatch one thread per destination texel across a destination that has the source dimensions and separate storage.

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

- Whole-group collectives run before divergent branches. A reduction inside a branch includes only active lanes
- `threads_per_simdgroup` stays full in a partial SIMD-group, where `simd_sum(1U)` counts the threads that run
- Mask `simd_ballot` to `[[threads_per_simdgroup]]` before counting votes or selecting broadcast lanes. Bits above the group width are undefined
- Kernels sizing arrays by their group state `[[required_threads_per_threadgroup(X, Y, Z)]]`, as a maximum lets a smaller group compute wrong values
- Preserve a pipeline's nonzero `requiredThreadsPerThreadgroup` in every dimension, including indirect dispatches
- Size flexible groups from the pipeline's `threadExecutionWidth`, `maxTotalThreadsPerThreadgroup`, and scratch requirements
- Dispatch independent elements with `dispatchThreads:threadsPerThreadgroup:` where the device supports nonuniform groups
- Dispatch whole groups for fixed tiles and scans. Give inactive lanes the reduction identity and suppress their output writes
- Allocate dynamic scratch with `setThreadgroupMemoryLength:atIndex:` in multiples of 16 bytes
- For cooperative tile loads, stride by the actual `threads_per_threadgroup` at grid edges and keep every thread reaching each `threadgroup_barrier`
- Lanes waiting on a lock can stall its holder. Prefer separate dispatches with barriers over cross-group spinning

On GPUs supporting framebuffer fetch, read a render attachment at the current fragment with `[[color(N)]]`:

```metal
[[fragment]] auto composite(const half4 base [[color(0)]], const half4 overlay [[color(1)]]) -> half4 { return overlay + base * (1.0h - overlay.a); }
```

## [04]-[COMPILATION_AND_ANALYSIS]

Build and analyze each source with the same architecture, deployment target, language, include order, definitions, and math flags. Collect compiler warnings during compilation because `--analyze` suppresses them. Invalidate each AIR object from its compiler dependencies and flags, then link the ordered objects.

```bash
xcrun -sdk macosx metal --config "$metal_config" -MMD -MF "$depfile" -gline-tables-only -frecord-sources -c "$shader" -o "$air"
xcrun -sdk macosx metal --config "$metal_config" --analyze --analyzer-output text "$shader"
xcrun -sdk macosx metal --config "$metal_config" -frecord-sources "$air" -o "$metallib"
```

- Use `<CFGDIR>` in a config path relative to the config file. Compile runtime source offline with options matching its `MTLCompileOptions`
- Record sources when compiling and linking. Use `-frecord-sources=flat` at link time to write a separate `.metallibsym` companion
- Use `static inline` for unexported functions. Inspect optimized AIR with `-S -emit-llvm` for surviving self-calls
- Keep variable-length folds at constant stack depth, as Shader Validation sets its own inlining and can keep a tail call the library build inlines
- Pass a fold's state transition into one bounded traversal and keep collective steps uniform

Inspect target GPU code with `metal-tt`. Compare the same specialization and architecture, and measure execution time separately.

```bash
jq -n --arg path "$metallib" --arg function "alias:lib#$kernel" \
  '{libraries: {paths: [{label: "lib", path: $path}]}, pipelines: {compute_pipelines: [{compute_function: $function}]}}' > "$kernel.mtlp-json"
xcrun metal-tt -arch "$architecture" "${kernel}.mtlp-json" -o "${kernel}.gpu"
xcrun metal-objdump -h -s --section=__compute "$kernel.gpu"
```

- Constant buffer loads at fixed offsets can move to a GPU constant program. Inspect the translation before moving arithmetic to the host

Math mode flags (`-fmetal-math-mode`, `MTLCompileOptions.mathMode`) permit these transformations:

| [INDEX] | [PROPERTY]                         | [FAST]                    | [RELAXED]                 | [SAFE]                     |
| :-----: | :--------------------------------- | :------------------------ | :------------------------ | :------------------------- |
|  [01]   | NaN or infinity inputs and outputs | Undefined                 | Preserved                 | Preserved                  |
|  [02]   | Reassociation of compensated sums  | Allowed                   | Allowed                   | Forbidden                  |
|  [03]   | Contraction of `a * b + c`         | Allowed across statements | Allowed across statements | Allowed within expressions |

- `-fmetal-math-fp32-functions=precise` (`MTLMathFloatingPointFunctionsPrecise`) selects precise FP32 `metal::` functions independently of math mode
- `#pragma METAL fp math_mode(<mode>)` changes arithmetic in its scope. Called functions retain their settings
- Set FP32 defaults with `MTL_MATH_FP32_FUNCTIONS` in Xcode. Explicit `fast::` and `precise::` calls retain their own precision
- `-fmetal-rtz-fp-conversion` rounds narrowing floating-point conversions toward zero. Arithmetic keeps its rounding behavior
- `metal` derives target triple and language revision from `-mmacosx-version-min` or `MACOSX_DEPLOYMENT_TARGET`, so commands pass no `-std=metal*`
- Use `#pragma METAL fp contract(off)` when separate rounding is required within an expression
- Choose `metal::fast::` per call when its input domain, special values, and error meet the numerical contract
- Use `precise::atan2` near zero, `sinpi`/`cospi`/`tanpi` for half turns, and `copysign(powr(abs(x), 1.0F / 3.0F), x)` where `metal::cbrt` is absent

## [05]-[COMMAND_QUEUES]

| [INDEX] | [WORK]                                                          | [QUEUE]            |
| :-----: | :-------------------------------------------------------------- | :----------------- |
|  [01]   | Own compute and render passes, tensors, machine learning passes | `MTL4CommandQueue` |
|  [02]   | Core Image and framework encoders taking `MTLCommandBuffer`     | `MTLCommandQueue`  |

- Order cross-queue dependencies with an `MTLSharedEvent`. On `MTL4CommandQueue`, place `signalEvent:value:` and `waitForEvent:value:` between commits
- Retain resources and keep their allocations resident until `MTL4CommandQueue` work completes
- Encode barriers or fences for conflicting accesses within an `MTL4CommandQueue`

## [06]-[LONG_WORK_AND_FAULTS]

Every app and the window server share one GPU, so the display waits behind a long command buffer. Metal cancels no committed buffer, macOS can let an endless kernel run on, and killing its process can leave it running until a restart, so limits act before the commit:
- Split long work over command buffers shorter than a display refresh, as dispatches within one buffer share its time limit
- Submit the smallest unit first, then size each buffer from the GPU interval in the last feedback, under a fixed limit
- Cut one heavy dispatch into tiles spread over buffers, as a dispatch longer than the display waits fails in a buffer of its own
- Clamp settings that multiply work (samples, iterations, substeps) where the host builds their record as well as in the shader
- Copy indirect dispatch counts through a kernel that writes 0 for a grid past its limit, as the GPU runs whatever their buffer holds
- Bound each CPU wait (`waitUntilSignaledValue:timeoutMS:`) and return an error its caller sees
- Time the oldest unfinished commit on a dispatch timer and give the device up after 3 seconds, as the window server waits 5
- Start that time once a commit becomes the oldest, as a queue of short buffers outlasts 3 seconds while each one runs well
- Wait for an event on the host and commit after it, as a buffer waiting on one counts as running

`MTL4CommitFeedback.error` reads `MTL4CommandQueueErrorTimeout` for every fault, so walk `underlyingErrors` to the code of domain `IOGPUCommandQueueErrorDomain`:

| [INDEX] | [CODE]            | [FAULT]                                                        | [ANSWER]                                      |
| :-----: | :---------------- | :------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | 2, 3, 14          | Timeout, hang, display kept waiting                            | Smaller work, or none until its input changes |
|  [02]   | 4                 | Submissions refused after repeated faults                      | GPU work of the process ends                  |
|  [03]   | 5                 | Discarded beside a fault of other work                         | Same work submitted again                     |
|  [04]   | 8                 | Out of memory                                                  | Caches freed, then one smaller attempt        |
|  [05]   | 9, 10, 11, 16, 17 | Invalid resource or input, address, protection, or stack fault | Shader withdrawn and logged as a defect       |

- One commit can hold a hang and buffers discarded behind it, so its work is blameless only where every leaf reads 5
- Failed and refused work can leave its events unsignaled, so its feedback stores the error, then the CPU signals each event a waiter needs

## [07]-[VALIDATION]

Run shader tests under both validation layers, then without them:

```bash
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
    MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 "$program"
```

- API Validation checks host encoding, including invalid bindings and launch dimensions
- Shader Validation instruments out-of-bounds accesses and use of nonresident resources
- With `MTL_SHADER_VALIDATION_DEFAULT_STATE=none`, opt pipelines in through `MTL4PipelineOptions.shaderValidation`
- `MTL_SHADER_VALIDATION_ENABLE_PIPELINES` selects labels or UIDs. Read `shaderValidation` on the compiled state for the effective setting
- Line tables map Shader Validation reports to source. Shader Validation zero-fills invalid reads and drops writes by default
- Ordering errors, partial-group mistakes, and NaN propagation can survive both validation layers
- `MTL_HUD_ENABLED=1` displays runtime GPU metrics during interactive profiling

## [08]-[CAPTURES_AND_LOGGING]

Use `metalperftrace collect --last "$window" "$directory"` for recent frame history and `metalperftrace overview --json "$trace"` to locate a slow interval. Metal System Trace shows CPU and GPU waits and overlap. Replay a scoped capture to inspect a dispatch's bindings, resource contents, and shader cost.

Launch with `MTL_CAPTURE_ENABLED=1` for a headless capture. To capture from code, create the device before checking `supportsDestination:`. Start capture with an `MTLCaptureDescriptor` targeting a `.gputrace` URL, submit and wait for the captured work, then call `stopCapture`. To capture an existing process, choose a boundary with `gpucapture boundaries --pid "$pid"`.

```bash
xcrun gpucapture start --pid "$pid" --boundary "$boundary" --output "$trace"
xcrun gpudebug --oneshot -q -t "$trace" -c "go commands/cb0/ce0/disp0" -c "fetch compute/buf[0] --out \"$dump\""
```

- For kernel `os_log_default` logging, compile with `-fmetal-enable-logging` and attach an `MTLLogState` with a handler to `MTL4CommandBufferOptions`
- Metal refuses captures in a process once it made an `MTLLogState`, so one run takes shader logs or captures
