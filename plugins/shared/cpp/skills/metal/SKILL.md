---
name: metal
description: "Use when writing, reviewing, or debugging Metal Shading Language kernels or host code running them, covering structures shared with a host, memory order, threadgroup and SIMD-group work, compiler flags, math modes, command queues, Metal 4 encoding, residency, heaps, indirect command buffers, barriers, pipeline states, forward progress, archives, tensors, machine learning passes, MPS, MPSGraph, MetalFX, Core Image kernels, validation layers, captures, and shader logging"
---

# [METAL]

Metal finishes work with a nil error after a kernel reads past its buffer, runs no thread, or reaches non-resident memory. Output compared against expected values under API Validation and Shader Validation proves a kernel, and a nil error alone proves nothing.

[REFERENCES]:
- [01]-[METAL_4](references/metal-4.md): Metal 4 creation, pipelined frame rings, residency sets, TBDR barriers, and `metal-cpp`
- [02]-[PIPELINES](references/pipelines.md): Function constants, `.unspecialized` specialization, `MTL4Compiler`, and forward progress
- [03]-[TENSORS](references/tensors.md): `MTLTensor` extents, `MetalPerformancePrimitives`, and `MTL4MachineLearningCommandEncoder` passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPS, MPSGraph, all four `MTL4FX*` scalers, SwiftUI vs `-fcikernel` shaders, and dual-queue Core Image

Use `cpp:build` for host compiler warnings, `cpp:interoperability` for Objective-C++ sources, C23 interfaces, and language bindings, and `cpp:debugging` for a defect in host code.

## [01]-[STRUCTURES_AND_CAPABILITY]

Verify hardware capability via `[device supportsFamily:MTLGPUFamilyMetal4]` (`device.supportsFamily(.metal4)` in Swift) before allocating `MTL4*` objects or encoding Metal 4 passes. Structures shared across MSL 4.1, C23, C++26, `metal-cpp`, and Swift live in one zero-pad header verified by `static_assert` and Metal shader reflection:

```c
#pragma once
#include <Metal/MTLAccelerationStructureTypes.h>
#include <simd/simd.h>
#ifdef __METAL_VERSION__
typedef device const float* Weights;
typedef metal::texture2d<float> Image;
#else
#include <stdint.h>
typedef uint64_t Weights;
typedef uint64_t Image;
#endif
typedef struct Record {
    MTLPackedFloat3 origin; float radius; simd_float4x4 transform;
    Weights weights; Image image; uint32_t flags; uint32_t reserved[3];
} Record;
#ifdef __cplusplus
static_assert(sizeof(Record) == 112 && __builtin_offsetof(Record, transform) == 16 && __builtin_offsetof(Record, flags) == 96);
#endif
```

- `MTLAccelerationStructureTypes.h` declares `MTLPackedFloat3` across C, C++, Swift, and MSL, and `simd/simd.h` compiles in MSL
- Explicit padding fields (`reserved`) satisfy `optin.performance.Padding` with `AllowedPad=0` so zero hidden tail padding exists
- Program-scope constants need `constant` in MSL; `<stdbool.h>` stays outside `#ifdef __METAL_VERSION__` guards
- Metal defines `__cplusplus`, checking `static_assert` and `__builtin_offsetof` in MSL 4.1 and C++26; `references/pipelines.md` covers reflection
- Hosts write `buffer.gpuAddress` and `texture.gpuResourceID._impl` into uniform structs and track resources via `MTLResidencySet`

Metal scalar and vector layouts map to these host types:

| [INDEX] | [METAL]         | [SIZE] | [C_AND_SWIFT]        | [CSHARP]                      |
| :-----: | :-------------- | :----: | :------------------- | :---------------------------- |
|  [01]   | `packed_float3` |   12   | `MTLPackedFloat3`    | `Vector3`                     |
|  [02]   | `float3`        |   16   | `simd_float3`        | `Vector128<float>`            |
|  [03]   | `float4`        |   16   | `simd_float4`        | `Vector128<float>`            |
|  [04]   | `packed_float4` |   16   | `simd_packed_float4` | `Vector4`                     |
|  [05]   | `float3x3`      |   48   | `simd_float3x3`      | `Vector128<float>` per column |
|  [06]   | `bool`          |   1    | `bool`               | `byte`                        |

- Swift places fields after a nested struct at `size`, whereas C and Metal align to `stride`; share the C header with Swift
- C# `Vector4` and `Matrix4x4` align to `4` bytes and `Vector128<float>` to `16`; read C# layout via `sizeof` and field addresses
- Load `.metallib` archives from an explicit bundle in Swift (`ShaderLibrary.bundle(.module)` in place of `ShaderLibrary.default`)

## [02]-[SHADING_LANGUAGE]

Expression-oriented MSL 4.1 kernels avoid divergent branches, bind `[[function_constant]]` flags for compile-time specialization, pass uniform structs by value (`const T`) instead of `const device T&`, and use `half4` arithmetic on Apple Silicon TBDR pipelines:

```metal
constant bool k_use_tonemap [[function_constant(0)]];
struct Grade_params { half exposure; half saturation; half2 reserved; };

[[visible]] auto grade_aces_approx(const half3 c) -> half3 {
    const half3 a = c * (c + 0.0245786h) - 0.000090537h;
    const half3 b = c * (0.983729h * c + 0.4329510h) + 0.238081h;
    return clamp(a / max(b, half3(1e-4h)), 0.0h, 1.0h);
}

[[stitchable]] auto tint_and_expose(const float2, const half4 color, const Grade_params params) -> half4 {
    const half3 linear = color.rgb * exp2(params.exposure);
    const half3 mapped = mix(half3(dot(linear, half3(0.2126h, 0.7152h, 0.0722h))), linear, params.saturation);
    return half4(clamp(select(mapped, grade_aces_approx(mapped), k_use_tonemap), 0.0h, color.a), color.a);
}
```

- `[[stitchable]]` exports SwiftUI `Shader` or Core Image functions; `[[visible]]` exports `visible_function_table<Signature>` targets
- `half` and `half4` double ALU throughput and halve tile-register footprint on Apple Silicon TBDR GPUs compared to `float4`
- `select(fallback, value, condition)` avoids SIMD divergence, and `[[function_constant]]` eliminates inactive arms completely at pipeline creation
- Return premultiplied `half4` with RGB clamped to `[0, alpha]` in UI and compositor shaders to prevent bright halo artifacts during blending

Compensated reductions guard local blocks with `#pragma METAL fp math_mode(safe)` and `#pragma METAL fp contract(off)`, while cross-threadgroup device memory requires explicit `coherent(device)` and `mem_flags`:

```metal
inline auto two_sum(const float a, const float b) -> float2 {
    #pragma METAL fp math_mode(safe)
    #pragma METAL fp contract(off)
    const float sum = a + b;
    const float delta = sum - a;
    return float2(sum, (a - (sum - delta)) + (b - delta));
}
```

```metal
[[kernel]] void publish_and_read(
    coherent(device) device atomic_uint* ready [[buffer(0)]],
    coherent(device) device uint* slot [[buffer(1)]],
    device uint* observed [[buffer(2)]],
    constant uint& round [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    slot[index] = round;
    atomic_store_explicit(&ready[index], round, memory_order_release, mem_flags::mem_device);
    if (atomic_load_explicit(&ready[index], memory_order_acquire, mem_flags::mem_device) == round) observed[index] = slot[index];
}
```

- `device` buffers and textures are coherent within one threadgroup alone unless qualified with `coherent(device)` or `memory_coherence_device`
- Release and acquire atomic fences fail to compile without explicit `mem_flags` (`mem_flags::mem_device` or `mem_flags::mem_threadgroup`)
- `access::read_write` textures require `image.fence()` between one thread's write and its subsequent read of the same texel

Threadgroup tiling and SIMD-group reductions use `[[max_total_threads_per_threadgroup(N)]]` to bound register allocation, strided loops over `threads_per_threadgroup` for partial grids, and SIMD collectives before threadgroup memory:

```metal
constexpr constant uint k_tile = 16;
constexpr constant uint k_span = k_tile + 2;

[[kernel, max_total_threads_per_threadgroup(256)]]
void box_blur(texture2d<half, access::read> src [[texture(0)]], texture2d<half, access::write> dst [[texture(1)]],
              uint2 pos [[thread_position_in_grid]], uint2 grp [[threadgroup_position_in_grid]],
              uint2 local [[thread_position_in_threadgroup]], uint2 threads [[threads_per_threadgroup]]) {
    threadgroup half4 tile[k_span][k_span];
    const int2 last = int2(int(src.get_width()), int(src.get_height())) - 1;
    const int2 origin = int2(grp * k_tile) - 1;
    for (uint y = local.y; y < k_span; y += threads.y)
        for (uint x = local.x; x < k_span; x += threads.x)
            tile[y][x] = src.read(uint2(clamp(origin + int2(int(x), int(y)), int2(0), last)));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    half4 sum = half4(0.0h);
    for (uint dy = 0; dy < 3; ++dy) for (uint dx = 0; dx < 3; ++dx) sum += tile[local.y + dy][local.x + dx];
    dst.write(sum / 9.0h, pos);
}
```

```metal
[[kernel]] void group_sum(
    device const float* values [[buffer(0)]], device atomic_float* total [[buffer(1)]],
    threadgroup float* partials [[threadgroup(0)]], uint index [[thread_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]], uint width [[threads_per_simdgroup]],
    uint simdgroup [[simdgroup_index_in_threadgroup]], uint simdgroups [[simdgroups_per_threadgroup]]) {
    const float partial = simd_sum(values[index]);
    if (lane == 0) partials[simdgroup] = partial;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (simdgroup == 0) {
        float acc = 0.0f;
        for (uint slot = lane; slot < simdgroups; slot += width) acc += partials[slot];
        acc = simd_sum(acc);
        if (lane == 0) atomic_fetch_add_explicit(total, acc, memory_order_relaxed);
    }
}
```

- `[[max_total_threads_per_threadgroup(256)]]` fixes occupancy at compile time within Apple Silicon's tile budget
- `setThreadgroupMemoryLength:atIndex:` takes `ceil(threadsPerThreadgroup / threadExecutionWidth)` floats rounded to a `16`-byte boundary
- `simd_sum` and `simd_prefix_*` collectives must run before branches; `simd_sum(1u)` counts active threads in partial SIMD-groups
- Spin locks contended inside one SIMD-group deadlock the holder; acquire locks from `simd_is_first()` lane alone

Tile shaders on Apple Silicon TBDR GPUs read on-chip render attachments directly via `[[color(N)]]` without spilling intermediate textures to system memory:

```metal
[[fragment]] auto composite_tile_half(half4 base [[color(0)]], half4 overlay [[color(1)]]) -> half4 {
    const half inv_alpha = 1.0h - overlay.a;
    return half4(overlay.rgb + base.rgb * inv_alpha, overlay.a + base.a * inv_alpha);
}
```

- `[[color(0)]]` and `[[color(1)]]` tile-fetch fragments execute in on-chip tile memory, keeping `.memoryless` intermediate attachments off DRAM

## [03]-[COMPILATION_AND_ANALYSIS]

Offline `.metal` compilation and static analysis share one configuration file passed via `--config` so builds and analyzer runs match without emitting stray `.plist` files into the working tree:

```bash
xcrun -sdk macosx metal --config .config/xcode/metal.cfg -mmacosx-version-min=27.0 -I <include_dir> -gline-tables-only <name>.metal -o <name>.metallib
xcrun -sdk macosx metal --config .config/xcode/metal.cfg -mmacosx-version-min=27.0 -I <include_dir> -x metal --analyze <name>.metal
```

- Pass `--config <path>/metal.cfg` with `-std=metal4.1`, `-ffp-contract=off`, `-fmetal-math-mode=safe`, `-fmetal-math-fp32-functions=precise`
- Calling `xcrun metal --analyze` without `--analyzer-output text` writes `.plist` report artifacts into the current directory
- `-sdk macosx` keeps `/usr/local/include` out of system search paths, preventing `-Wpoison-system-directories` failures
- Kernels require `[[kernel]]` over bare `kernel`, and helper functions need `static`, `inline`, `[[visible]]`, or `[[stitchable]]`
- Run-time shader sources compile offline under these flags in CI, because `newLibraryWithSource:options:error:` hides warnings on nil error

Math mode flags (`-fmetal-math-mode`, `MTLCompileOptions.mathMode`) control expression survival across fast, relaxed, and safe modes:

| [INDEX] | [EXPRESSION]                      | [FAST]       | [RELAXED]    | [SAFE]                            |
| :-----: | :-------------------------------- | :----------- | :----------- | :-------------------------------- |
|  [01]   | `isnan(x)`, `isinf`, `isfinite`   | Holds        | Holds        | Holds                             |
|  [02]   | `x != x`                          | False        | Either       | Holds                             |
|  [03]   | Compensated sum `a + (b - a) - b` | 0            | 0            | Holds                             |
|  [04]   | `sin(x)`, `exp(x)`                | Fast variant | Fast variant | Fast variant without precise flag |
|  [05]   | `a * b + c` in one statement      | Fused        | Fused        | Fused without `contract(off)`     |

- `-fmetal-math-fp32-functions=precise` (`MTLMathFloatingPointFunctionsPrecise`) forces accurate transcendental math even under safe mode
- `#pragma METAL fp contract(off)` or `-ffp-contract=off` disables FMA contraction required by error-free transformations (`a * b - product`)
- `#pragma METAL fp math_mode(safe)` inside a function body restores IEEE safety for one helper inside a fast-math shader library
- `#pragma METAL fp math_mode(fast)` speeds up pure color or geometry math locally inside a safe-mode library without weakening compensated code
- Loops follow C++ forward-progress rules: infinite loops without side effects compile to `unreachable`, and non-atomic spin loads hoist out

## [04]-[COMMAND_QUEUES]

| [INDEX] | [WORK]                                                             | [QUEUE]            |
| :-----: | :----------------------------------------------------------------- | :----------------- |
|  [01]   | Own compute and render passes, tensors, machine learning passes    | `MTL4CommandQueue` |
|  [02]   | Core Image, MPS image kernels, MPSGraph encoded among other passes | `MTLCommandQueue`  |
|  [03]   | MPSGraph run whole, MPS `NDArray` kernels, MetalFX                 | Either             |

- `MTLSharedEvent` orders work across `MTL4CommandQueue` and `MTLCommandQueue` over shared resources; commit order alone leaves stale reads
- Metal 4 command buffers encode no event directly; `MTL4CommandQueue` runs `signalEvent:value:` and `waitForEvent:value:` between commits
- Metal 4 command buffers neither retain resources nor track hazards; hosts keep allocations resident until GPU feedback completes

## [05]-[VALIDATION]

Run every shader suite under both API Validation and Shader Validation before comparing pixel outputs without validation:

```bash
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
    MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 <program>
```

- Compile `.metallib` with `-gline-tables-only` so Shader Validation reports exact `<file>:<line>:<column>` fault locations
- Set validation variables before creating `MTLDevice`, including `MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1` for stderr fault output
- Shader Validation reads `0` on faults and drops writes, masking errors unless `MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1` aborts with exit `134`
- `MTL_HUD_ENABLED=1` overlays frame cadence, GPU utilization, and memory residency stats live during interactive profiling

Defects without validation produce these silent symptoms:

| [INDEX] | [DEFECT]                                                      | [WITHOUT_VALIDATION]               | [REPORTED_BY]             |
| :-----: | :------------------------------------------------------------ | :--------------------------------- | :------------------------ |
|  [01]   | Buffer access past its end, inside mapped memory              | Neighbor read or overwritten       | Shader Validation         |
|  [02]   | Buffer access past mapped memory or through a null address    | Read 0, lost write                 | Shader Validation         |
|  [03]   | Buffer, texture, or tensor that is not resident               | Right value, 0, or GPU fault       | Shader Validation         |
|  [04]   | Buffer binding or threadgroup memory length unset             | Null or zero-length memory         | API and Shader Validation |
|  [05]   | `threadsPerThreadgroup` above `maxTotalThreadsPerThreadgroup` | No thread runs                     | API Validation            |
|  [06]   | Grid past `65535` read through a `ushort` position            | Positions wrap                     | API Validation            |
|  [07]   | Required function constant unset                              | Pipeline state built, constant `0` | API Validation            |
|  [08]   | Same buffer bound at separate indices with aliasing writes    | Stale reads                        | None                      |
|  [09]   | Texture read after write without `fence()`                    | Old texel                          | None                      |
|  [10]   | Barrier missing between dependent dispatches                  | Partial or completely stale reads  | None                      |
|  [11]   | Relaxed atomic flag publishing other memory                   | Stale reads                        | None                      |
|  [12]   | SIMD-group function called inside a branch                    | Reduces active threads alone       | None                      |
|  [13]   | Tile loaded by thread position in a partial threadgroup       | Unloaded threadgroup memory        | None                      |
|  [14]   | `execution_simdgroups<N>` run with wrong SIMD-group count     | Wrong products                     | None                      |
|  [15]   | Spin lock contended by lanes of one SIMD-group                | Holder stalls while lanes spin     | None                      |

## [06]-[CAPTURES_AND_LOGGING]

Headless GPU captures and shader logs diagnose faults outside Xcode:
1. Launch with `MTL_CAPTURE_ENABLED=1` and create `MTLDevice` before `MTLCaptureManager` (`supportsDestination:` returns `NO` beforehand)
2. Capture to a `.gputrace` URL via `MTLCaptureDescriptor`, wait for completion, stop capture, and inspect buffers offline:

```bash
xcrun gpucapture --program <program> --output <trace>.gputrace
xcrun gpudebug --oneshot -q -t <trace>.gputrace -c "go commands/cb0/ce0/disp0" -c "fetch compute/buf[0] --out <file>.bin"
```

- `gpudebug` writes `--out`-omitted fetches into a temporary directory under `$TMPDIR`; `--oneshot` ignores `-o`
- Kernel `os_log_default` logs arrive on host only with `-fmetal-enable-logging` and `MTLLogState` attached to `MTL4CommandBufferOptions`

## [07]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                  | [CORRECT_FORM]                                                    |
| :-----: | :------------------------------------------------------------ | :---------------------------------------------------------------- |
|  [01]   | Encoding Metal 4 passes without `supportsFamily(.metal4)`     | Gate Metal 4 setup on `MTLGPUFamilyMetal4` capability check       |
|  [02]   | Passing `const device T&` into MSL helper functions           | Pass small uniform records by value `const T`                     |
|  [03]   | Using `float4` everywhere in TBDR UI/compositor shaders       | Use `half4` arithmetic and premultiplied `[0, alpha]` invariants  |
|  [04]   | Compensated math (`two_sum`) under global fast-math mode      | Guard compensated blocks with `math_mode(safe)` + `contract(off)` |
|  [05]   | Calling `xcrun metal --analyze` without `--config`            | Pass `--config` with `--analyzer-output text`; avoid `.plist`     |
|  [06]   | Relying on Metal 4 command buffers to retain resources        | Hold allocations in committed `MTLResidencySet` until feedback    |
|  [07]   | Blocking per frame with `dispatch_semaphore_wait`             | Pipeline `Frame_slot` rings via `MTLSharedEvent` + feedback       |
|  [08]   | Redefining shared GPU uniform structs manually in Swift       | Share one zero-pad C header checked by `static_assert`            |
|  [09]   | Including `<stdbool.h>` unconditionally in dual Metal headers | Guard `<stdbool.h>` behind `#ifndef __METAL_VERSION__`            |
|  [10]   | Encoding Core Image directly onto `MTL4CommandQueue`          | Run Core Image on `MTLCommandQueue` synced via `MTLSharedEvent`   |
|  [11]   | Using `offsetof` inside shared Metal/C++ headers              | Use `__builtin_offsetof` inside `#ifdef __cplusplus`              |
|  [12]   | Leaving tail padding in uniform ABI structs                   | Add explicit `uint32_t reserved` fields (`AllowedPad=0`)          |
|  [13]   | Binding memoryless textures to compute encoders               | Restrict `.memoryless` textures to TBDR render attachments        |
|  [14]   | Including `.fragment` or `.tile` in `afterEncoderStages`      | Keep TBDR stage barriers clean; fence compute/dispatch stages     |
|  [15]   | Using bare `kernel` keyword instead of `[[kernel]]`           | Annotate compute entry points with `[[kernel]]`                   |
|  [16]   | Calling `simd_sum` inside thread-divergent `if` blocks        | Execute SIMD collectives over whole SIMD-groups before branching  |
|  [17]   | Writing to `access::read_write` textures and reading back     | Call `image.fence()` between write and subsequent read            |
|  [18]   | Spinning extra lanes in one SIMD-group on one mutex           | Acquire atomic spin locks from `simd_is_first()` lane alone       |
|  [19]   | Compiling `-fcikernel` for `[[stitchable]]` functions         | Link Core Image `[[stitchable]]` with `-framework CoreImage`      |
|  [20]   | Launching SwiftUI `[[stitchable]]` with unspecialized flags   | Compile SwiftUI shaders via `ShaderLibrary` / `compile(as:)`      |
|  [21]   | Using `dispatchThreadgroups` with `if (gid >= n) return`      | Dispatch exact thread counts with `dispatchThreads:`              |
|  [22]   | Ignoring `MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1`           | Set stderr reporting and `ABORT_ON_FAULT=1` in test runs          |
|  [23]   | Creating `MTLCaptureManager` before `MTLDevice` creation      | Create `MTLDevice` first so `supportsDestination:` returns YES    |
|  [24]   | Relying on `std::is_pod` or `Marshal.SizeOf` for GPU layout   | Check `sizeof`, `__builtin_offsetof`, and `MTL4ShaderReflection`  |
|  [25]   | Omitting `-fmetal-enable-logging` while testing `MTLLogState` | Compile shader libraries with `-fmetal-enable-logging` in Debug   |
|  [26]   | Dispatching unspecialized functions with function constants   | Specialize constants via `MTL4SpecializedFunctionDescriptor`      |
|  [27]   | Attaching >32 residency sets onto one command queue           | Consolidate into 3-tier sets (persistent, transient, deferred)    |
|  [28]   | Mutating `MTL4ArgumentTable` without copying per dispatch     | Rebind freely between dispatches; encoders snapshot on dispatch   |
