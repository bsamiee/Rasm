---
name: metal
description: "Use when writing, reviewing, or debugging Metal Shading Language kernels or host code running them, covering structures shared with a host, memory order, threadgroup and SIMD-group work, compiler flags, math modes, command queues, Metal 4 encoding, residency, heaps, indirect command buffers, barriers, pipeline states, forward progress, archives, tensors, machine learning passes, MPS, MPSGraph, MetalFX, Core Image kernels, validation layers, captures, and shader logging"
---

# [METAL]

Metal finishes work with a nil error after a kernel reads past its buffer, runs no thread, or reaches non-resident memory, so output compared against expected values under API Validation and Shader Validation proves a kernel.

[REFERENCES]:
- [01]-[METAL_4](references/metal-4.md): Metal 4 objects, residency, barriers, and encoding
- [02]-[PIPELINES](references/pipelines.md): Pipeline states, archives, reflection, and forward progress
- [03]-[TENSORS](references/tensors.md): Tensor kernels and machine learning passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPS, MPSGraph, MetalFX, Core Image, and SwiftUI shaders

Use `cpp:build` for host compiler warnings, `cpp:interoperability` for Objective-C++ sources, C23 interfaces, and language bindings, and `cpp:debugging` for a defect in host code.

## [01]-[STRUCTURES_AND_CAPABILITY]

`[device supportsFamily:MTLGPUFamilyMetal4]` gates every `MTL4*` object. One header declares each structure MSL, C23, C++26, and Swift share, and `static_assert` holds its layout in every language reading it:

```c
#pragma once
#include <Metal/MTLAccelerationStructureTypes.h>
#include <simd/simd.h>
#ifdef __METAL_VERSION__
typedef const device float* Weights;
typedef metal::texture2d<float> Image;
#else
#include <stdint.h>
typedef uint64_t Weights;
typedef uint64_t Image;
#endif
typedef struct Record {
    MTLPackedFloat3 origin;
    float radius;
    simd_float4x4 transform;
    Weights weights;
    Image image;
    uint32_t flags;
    uint32_t reserved[3];
} Record;

static_assert(sizeof(Record) == 112 && __builtin_offsetof(Record, transform) == 16 && __builtin_offsetof(Record, flags) == 96);
```

- `MTLAccelerationStructureTypes.h` declares `MTLPackedFloat3` across C, C++, Swift, and MSL, and `simd/simd.h` compiles in MSL
- `reserved` states the tail padding, so `optin.performance.Padding` passes with `AllowedPad=0`
- MSL has no `offsetof` or `<stdbool.h>`, so layouts read `__builtin_offsetof` and `<stdbool.h>` sits beside `<stdint.h>`
- Hosts write `buffer.gpuAddress` into `weights` and `texture.gpuResourceID._impl` into `image`, and keep both resident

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
- `ShaderLibrary.bundle(.module)` loads a package's `.metallib`, as `ShaderLibrary.default` reads the main bundle

## [02]-[SHADING_LANGUAGE]

Stitchable functions take settings as vector arguments, and a coefficient under `mix` replaces each flag:

```metal
inline auto filmic(const half3 c) -> half3 {
    const half3 a = c * (c + 0.0245786h) - 0.000090537h;
    const half3 b = c * (0.983729h * c + 0.4329510h) + 0.238081h;
    return a / b;
}

[[stitchable]] auto grade(const float2, const half4 color, const float3 settings) -> half4 {
    const auto [exposure, saturation, curve] = half3(settings);
    const half3 exposed = color.rgb * exp2(exposure);
    const half3 saturated = mix(half3(dot(exposed, half3(0.2126h, 0.7152h, 0.0722h))), exposed, saturation);
    return half4(clamp(mix(saturated, filmic(saturated), curve), 0.0h, color.a), color.a);
}
```

- `[[stitchable]]` exports SwiftUI `Shader` or Core Image functions; `[[visible]]` exports `visible_function_table<Signature>` targets
- `half4` takes half the registers of `float4`, which raises `maxTotalThreadsPerThreadgroup` of pipelines bound by registers
- RGB clamps to `[0, alpha]`, as compositors read premultiplied color and a larger value leaves a bright halo

Error-free transformations restore safe math inside their own body, so one library keeps fast math elsewhere:

```metal
inline auto two_sum(const float a, const float b) -> float2 {
#pragma METAL fp math_mode(safe)
    const float sum = a + b;
    const float delta = sum - a;
    return float2(sum, (a - (sum - delta)) + (b - delta));
}
```

- Sums need safe math alone, and a written product error `a * b - product` takes `#pragma METAL fp contract(off)` or `fma(a, b, -product)`

Threads of different threadgroups exchange memory through `coherent(device)` and a release-acquire pair naming its `mem_flags`:

```metal
[[kernel]] void exchange(coherent(device) device atomic_uint* ready [[buffer(0)]],
                         coherent(device) device uint* slots [[buffer(1)]],
                         device uint* observed [[buffer(2)]],
                         constant uint& round [[buffer(3)]],
                         uint index [[thread_position_in_grid]],
                         uint count [[threads_per_grid]]) {
    const uint peer = count - 1U - index;
    slots[index] = round + index;
    atomic_store_explicit(&ready[index], round, memory_order_release, mem_flags::mem_device);
    observed[index] = atomic_load_explicit(&ready[peer], memory_order_acquire, mem_flags::mem_device) == round ? slots[peer] : ~0U;
}
```

- `?:` reads `slots[peer]` after the acquire sees `round` alone, where `select` would evaluate both arms
- `device` buffers and textures are coherent within one threadgroup unless `coherent(device)` or `memory_coherence_device` qualifies them
- Release and acquire operations fail to compile without `mem_flags`
- `access::read_write` textures take `image.fence()` between one thread's write and its next read of the same texel

Neighborhoods fold over a tap index, and the sampler handles edges in place of clamped coordinates:

```metal
template <int... Tap>
inline auto binomial(const texture2d<half, access::read> image, const int2 p, integer_sequence<int, Tap...>) -> half4 {
    constexpr sampler edge(coord::pixel, address::clamp_to_edge);
    return (... + (image.read(edge, p, int2(Tap % 3 - 1, Tap / 3 - 1)) * half((2 - abs(Tap % 3 - 1)) * (2 - abs(Tap / 3 - 1))))) / 16.0h;
}

[[kernel]] void
blur(texture2d<half, access::read> source [[texture(0)]], texture2d<half, access::write> target [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    target.write(binomial(source, int2(p), make_integer_sequence<int, 9>{}), p);
}
```

Appends count a SIMD-group's kept items once, so contention falls by the SIMD width:

```metal
[[kernel]] void append_live(const device float4* items [[buffer(0)]],
                            device float4* live [[buffer(1)]],
                            device atomic_uint& count [[buffer(2)]],
                            uint index [[thread_position_in_grid]]) {
    const float4 item = items[index];
    const bool kept = item.w > 0.0F;
    const uint total = simd_sum(uint(kept));
    const uint rank = simd_prefix_exclusive_sum(uint(kept));
    const uint start = simd_broadcast_first(simd_is_first() ? atomic_fetch_add_explicit(&count, total, memory_order_relaxed) : 0U);
    if (kept) {
        live[start + rank] = item;
    }
}
```

- Collectives run ahead of a branch, as one inside it reduces active threads alone
- `threads_per_simdgroup` stays full in a partial SIMD-group, where `simd_sum(1U)` counts the threads that run
- `setThreadgroupMemoryLength:atIndex:` takes lengths in multiples of `16` bytes
- `[[max_total_threads_per_threadgroup(<n>)]]` makes a pipeline hold `<n>` threads on every GPU, at the cost of spilled registers
- Grids leave partial threadgroups at their edges, so threads filling shared threadgroup memory stride by `threads_per_threadgroup`
- Spin locks take one contender per SIMD-group (`simd_is_first()`), as waiting threads keep the holder from advancing

Tile fragments read render attachments in place through `[[color(N)]]`, so `.memoryless` intermediates never reach memory:

```metal
[[fragment]] auto composite(const half4 base [[color(0)]], const half4 overlay [[color(1)]]) -> half4 { return overlay + base * (1.0h - overlay.a); }
```

## [03]-[COMPILATION_AND_ANALYSIS]

Compilation and static analysis read one `--config` file, so both run under the same flags:

```bash
xcrun -sdk macosx metal --config <dir>/metal.cfg -mmacosx-version-min=27.0 -I <include_dir> -gline-tables-only <name>.metal -o <name>.metallib
xcrun -sdk macosx metal --config <dir>/metal.cfg -mmacosx-version-min=27.0 -I <include_dir> -x metal --analyze <name>.metal
```

- `metal.cfg` holds `-std=metal4.1`, the math flags, warnings, and analyzer options, `<CFGDIR>` naming its own folder
- `--analyzer-output text` prints findings, where the default writes a `.plist` into the current folder
- `-sdk macosx` keeps `/usr/local/include` out of system search paths, preventing `-Wpoison-system-directories` failures
- Entry points take `[[kernel]]`, and helpers `inline`, `[[visible]]`, or `[[stitchable]]`, under `-Wmissing-prototypes`
- Run-time shader sources compile offline under these flags in CI, because `newLibraryWithSource:options:error:` hides warnings on nil error

Math mode flags (`-fmetal-math-mode`, `MTLCompileOptions.mathMode`) control expression survival across fast, relaxed, and safe modes:

| [INDEX] | [EXPRESSION]                      | [FAST]       | [RELAXED]    | [SAFE]                            |
| :-----: | :-------------------------------- | :----------- | :----------- | :-------------------------------- |
|  [01]   | `isnan(x)`, `isinf`, `isfinite`   | Holds        | Holds        | Holds                             |
|  [02]   | `x != x`                          | False        | Holds        | Holds                             |
|  [03]   | Compensated sum `a + (b - a) - b` | 0            | 0            | Holds                             |
|  [04]   | `sin(x)`, `exp(x)`                | Fast variant | Fast variant | Fast variant without precise flag |
|  [05]   | `a * b + c`, contraction on       | Fused        | Fused        | Fused                             |

- `-fmetal-math-fp32-functions=precise` (`MTLMathFloatingPointFunctionsPrecise`) forces accurate transcendental math even under safe mode
- `#pragma METAL fp math_mode(fast)` opens one function's color or geometry math inside a safe library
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

Shader suites run under API Validation and Shader Validation first, then compare output without them:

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
|  [16]   | NaN or infinity a kernel writes                               | Spreads through later reads        | None                      |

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

| [INDEX] | [WRONG_FORM]                                               | [CORRECT_FORM]                                          |
| :-----: | :--------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `constant T&` parameters of helper functions               | `const T` by value                                      |
|  [02]   | `dispatchThreadgroups:` with `if (index >= count) return;` | `dispatchThreads:` of `count` threads                   |
|  [03]   | Uniform structure declared again in Swift or C#            | Shared C header, generated binding                      |
|  [04]   | `std::is_pod` or `Marshal.SizeOf` as proof of a GPU layout | `sizeof`, `__builtin_offsetof`, and pipeline reflection |
|  [05]   | Function constants in a SwiftUI `[[stitchable]]` function  | Coefficient argument, as `Shader` sets no constant      |
