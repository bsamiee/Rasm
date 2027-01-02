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
- [05]-[SHADING](references/shading.md): GPU families, composition, local slopes, numeric modes, stencils, and exchange between threadgroups
- [06]-[APPEARANCE](references/appearance.md): Effect controls, distributions, materials, filter support, lighting, color, and motion

Use `cpp:interoperability` for host language bindings and `cpp:cpp-testing` for GPU test oracles.

## [01]-[DEVICES_AND_FAMILIES]

Use the device the caller supplies, and create queues, libraries, and resources on it. Command-line hosts without one call `MTLCreateSystemDefaultDevice()` and report nil as a missing device:
- `MTLCreateSystemDefaultDevice()` needs CoreGraphics linked into the process
- `-dead_strip_dylibs` drops CoreGraphics from a host using none of its symbols, and `-needed_framework CoreGraphics` keeps it
- Pass the framework path from `find_library` to CMake's `$<LINK_LIBRARY:NEEDED_FRAMEWORK,...>` when links require targets or absolute paths

Gate each kernel through `supportsFamily:` on the family Apple's Metal Feature Set Tables assign its functions, and never on a device name. Paravirtual GPUs of virtual machines can report families below Apple7 and no Metal3, and the macOS 27 SDK deprecates `MTLGPUFamilyMac2` and the `MTLGPUFamilyCommon` cases.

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
- Build the library and host from the same declarations. For separate deployments, pair host and shader by a digest of the shared headers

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

Write transforms as value-returning functions and give entry points resource reads, collectives, and writes.

1. State the result as a function of position and pixel footprint. Supply samples through values or callables
2. Name what varies and how often: compile time, pipeline, dispatch, element, or pixel. Bind each value at its own rate
3. Return everything a consumer derives (value, slope, coverage, identity) from the one evaluation that knows it
4. Choose templates for fixed operations, stitching for a graph fixed at link time, and a function table for a callee selected in the shader
5. Fuse pointwise work where saved transfers justify extra live state. Preserve observable conversions and dependencies between threadgroups
6. Budget bytes, repeated evaluations, and live storage per pass. Choose formats that preserve range and precision

Resolve language availability from the selected toolchain's declarations and flags.

```bash
rg -n "$member" "$(xcrun metal -print-resource-dir)/include/metal"
```

- Use `[[stitchable]]` for functions a stitching graph composes and `[[visible]]` for functions called through a `visible_function_table<Signature>`
- Choose half precision where its range and rounding meet the error budget. Check register pressure and occupancy when investigating throughput
- Keep a function constant and the binding layout it changes together when constructing the pipeline

Bound each dispatch in the shader using the available input extent and the work limit. Saturating controls stop at their declared maximum. Complete operations carry the remaining range and state between dispatches and consume all accepted input.

- Use `metal::subsat(end, first)` for an unsigned remaining count. Form a last index only for a nonempty range
- Count nested visits across the grid, including setup, transitions and final updates. Applying the last winner can take another traversal
- Give state-driven loops an integer bound. Under nearest-even rounding, `t += 1` stops moving a `half` at 2¹¹ and a `float` at 2²⁴

This partition reserves space at both ends of a disjoint output. Initialize both counters to zero, dispatch an exact 1D grid over the input and order consumers after the writes. SIMD groups reserve in unspecified order. Use a global prefix scan when order must survive.

```metal
[[kernel]] void partition_live(const device float4* items [[buffer(0)]],
                               device float4* partitioned [[buffer(1)]],
                               device metal::atomic_uint* ends [[buffer(2)]],
                               uint index [[thread_position_in_grid]],
                               uint count [[threads_per_grid]]) {
    const float4 item = items[index];
    const bool kept = item.w > 0.0F;
    const uint2 sides = uint2(uint(kept), uint(!kept));
    const uint2 totals = metal::simd_sum(sides);
    const uint2 ranks = metal::simd_prefix_exclusive_sum(sides);
    const auto reserve = [&](const uint side) { return metal::atomic_fetch_add_explicit(&ends[side], totals[side], metal::memory_order_relaxed); };
    const uint2 starts = metal::simd_broadcast_first(metal::simd_is_first() ? uint2(reserve(0U), reserve(1U)) : uint2(0U));
    partitioned[kept ? starts.x + ranks.x : count - 1U - (starts.y + ranks.y)] = item;
}
```

- A SIMD reduction includes only participating lanes. Compute whole-group results before divergent branches or after reconvergence
- Mask `simd_ballot` to `[[threads_per_simdgroup]]` before counting votes or selecting broadcast lanes. Bits above the group width are undefined
- Declare `[[required_threads_per_threadgroup(X, Y, Z)]]` when the algorithm requires that shape. A maximum allows smaller groups
- Preserve a pipeline's nonzero `requiredThreadsPerThreadgroup` in every dimension, including indirect dispatches
- Size flexible groups from execution width, pipeline and device limits, scratch and work per lane
- For one group visiting N items at most K per lane, require at least `ceil(N/K)` lanes or change the traversal. Two groups elect two winners
- To elect one global winner across groups, reduce their candidates with the same tie break before the next dependent step
- Dispatch independent elements with `dispatchThreads:threadsPerThreadgroup:` where the device supports nonuniform groups
- Dispatch whole groups for fixed tiles and scans. Give padding threads the reduction identity and suppress their invalid loads and stores
- For cooperative tile loads, stride by the actual `threads_per_threadgroup` at grid edges and keep every thread reaching each `threadgroup_barrier`
- Lanes waiting on a lock can stall its holder. Prefer separate dispatches with barriers over cross-group spinning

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

Inspect target GPU code with `metal-tt`. Compare the same specialization and architecture, and measure execution time separately.

```bash
jq -n --arg path "$metallib" --arg function "alias:lib#$kernel" \
  '{libraries: {paths: [{label: "lib", path: $path}]}, pipelines: {compute_pipelines: [{compute_function: $function}]}}' > "$kernel.mtlp-json"
xcrun metal-tt -arch "$architecture" "${kernel}.mtlp-json" -o "${kernel}.gpu"
xcrun metal-objdump -h -s --section=__compute "$kernel.gpu"
```

- Constant buffer loads at fixed offsets can move to a GPU constant program. Inspect the translation before moving arithmetic to the host
- Time rival forms in one run, alternating them, and compare ratios, as clock changes and other GPU work move absolute times
- State `-std` once in the shared config. It raises a lower `-mmacosx-version-min` to the first system that runs the language, and the default follows the deployment target
- Pass the config to the link as well. AIR newer than the link's deployment target is left out of the library with a warning and exit status 0
- State `-fno-finite-loops` in the config, as the compiler otherwise deletes a loop it cannot prove finite

## [05]-[COMMAND_QUEUES]

| [INDEX] | [WORK]                                                          | [QUEUE]            |
| :-----: | :-------------------------------------------------------------- | :----------------- |
|  [01]   | Own compute and render passes, tensors, machine learning passes | `MTL4CommandQueue` |
|  [02]   | Core Image and framework encoders taking `MTLCommandBuffer`     | `MTLCommandQueue`  |

- Use `MTLEvent` between queues on one device and `MTLSharedEvent` for CPU, cross-device or cross-process synchronization
- On `MTL4CommandQueue`, place `signalEvent:value:` and `waitForEvent:value:` between commits
- Retain resources and keep their allocations resident until `MTL4CommandQueue` work completes
- Encode barriers or fences for conflicting accesses within an `MTL4CommandQueue`

## [06]-[LONG_WORK_AND_FAULTS]

Long commands delay competing GPU work, including display rendering. Bound work before committing, as committed buffers can outlive their CPU waiter.

- Size commits from the execution budget and observed GPU intervals. A commit interval can span many overlapping dispatches
- For unfamiliar divisible work, estimate cost from a small legal partition. Keep indivisible operations whole
- Split independent regions with their origins and input margins. Preserve order and collective scope wherever partial results must compose
- Reject work the operation cannot represent before submission. Derive indirect launch counts from the bounded work they describe
- Keep the caller's deadline across waits. A separate no-progress timer can start when a commit becomes the oldest outstanding one
- A timeout ends the wait. Keep submitted allocations, allocator storage and callback state alive until their last use
- When an external dependency can exceed a queue wait's limit, submit after that dependency signals

Read `MTL4CommitFeedback.error` and its underlying errors for faults from any buffer in the commit. Return failures to CPU waiters through feedback, since GPU events can remain unsignaled. Choose recovery from the documented error and the operation's state.

## [07]-[VALIDATION]

API Validation diagnoses host encoding faults such as invalid bindings and launch dimensions. Shader Validation instruments shader execution to diagnose faults such as out-of-bounds accesses and nonresident resources. Instrumentation changes shader work and can change the failure. Ordering mistakes, partial-group errors, and NaN propagation can survive both layers.

For a failure investigation that needs both layers and a stop at the first reported shader fault, launch the affected program with these options.

```bash
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
    MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 "$program"
```

- With `MTL_SHADER_VALIDATION_DEFAULT_STATE=none`, opt pipelines in through `MTL4PipelineOptions.shaderValidation`
- `MTL_SHADER_VALIDATION_ENABLE_PIPELINES` selects labels or UIDs. Read `shaderValidation` on the compiled state for the effective setting
- Line tables map Shader Validation reports to source. Shader Validation zero-fills invalid reads and drops writes by default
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
