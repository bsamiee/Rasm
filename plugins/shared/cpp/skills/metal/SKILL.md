---
name: metal
description: "Use when writing, reviewing, or debugging Metal Shading Language kernels or host code running them, covering structures shared with a host, memory order, threadgroup and SIMD-group work, compiler flags, math modes, command queues, Metal 4 encoding, residency, heaps, indirect command buffers, barriers, pipeline states, forward progress, archives, tensors, machine learning passes, MPS, MPSGraph, MetalFX, Core Image kernels, validation layers, captures, and shader logging"
---

# [METAL]

Covers Metal 4.1 shaders and Metal 4 host encoding. Use `cpp:testing` for GPU test oracles and readback assertions.

[REFERENCES]:
- [01]-[METAL_4](references/metal-4.md): Metal 4 objects, residency, barriers, and encoding
- [02]-[PIPELINES](references/pipelines.md): Pipeline states, archives, reflection, and forward progress
- [03]-[TENSORS](references/tensors.md): Tensor kernels and machine learning passes
- [04]-[FRAMEWORKS](references/frameworks.md): MPS, MPSGraph, MetalFX, Core Image, and SwiftUI shaders

Use `cpp:build` for host compiler warnings, `cpp:interoperability` for Objective-C++ sources, C23 interfaces, and language bindings, and `cpp:debugging` for a defect in host code.

## [01]-[STRUCTURES_AND_CAPABILITY]

Require `[device supportsFamily:MTLGPUFamilyMetal4]` for Metal 4 queues and query support for specialized operations. Declare host-shared structures in one header compiled by MSL, C23, and C++26 and imported by Swift, with layout assertions:

```c
#pragma once
#include <Metal/MTLAccelerationStructureTypes.h>
#include <simd/simd.h>
#ifdef __METAL_VERSION__
#include <metal_stdlib>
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

static_assert(sizeof(Record) == 112 && alignof(Record) == 16);
static_assert(__builtin_offsetof(Record, transform) == 16 && __builtin_offsetof(Record, weights) == 80);
static_assert(__builtin_offsetof(Record, image) == 88 && __builtin_offsetof(Record, flags) == 96);
```

- `MTLAccelerationStructureTypes.h` declares `MTLPackedFloat3` across C, C++, Swift, and MSL, and `simd/simd.h` compiles in MSL
- `reserved` states the tail padding, so `optin.performance.Padding` passes with `AllowedPad=0`
- `[=]` lays closure captures out in first-use order, so closures mixing capture sizes list them by descending alignment to pass the same check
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

Stitchable functions take uniform coefficients as arguments, which hosts derive once per draw, as `exp2(exposure)` would otherwise run per pixel. This SDR grade applies its nonlinear curve to straight color and returns premultiplied color:

```metal
static inline auto filmic(const float3 c) -> float3 {
    return (c * (c + 0.0245786F) - 0.000090537F) / (c * (0.983729F * c + 0.4329510F) + 0.238081F);
}

[[stitchable]] auto grade(const float2, const half4 color, const float3 settings) -> half4 {
    const auto [gain, saturation, curve] = settings;
    const float3 straight = color.a > 0.0h ? float3(color.rgb) / float(color.a) : float3(0.0F);
    const float3 exposed = straight * gain;
    const float3 saturated = mix(float3(dot(exposed, float3(0.2126F, 0.7152F, 0.0722F))), exposed, saturation);
    return half4(half3(saturate(mix(saturated, filmic(saturated), curve)) * float(color.a)), color.a);
}
```

- `[[stitchable]]` exports SwiftUI `Shader` or Core Image functions; `[[visible]]` exports `visible_function_table<Signature>` targets
- Half precision can lower register pressure; read the resulting pipeline thread limit and profile occupancy
- SDR RGB is bounded by alpha after premultiplication; HDR and extended-range destination spaces can exceed that bound

Error-free transformations restore safe math inside their own body, so one library keeps fast math elsewhere:

```metal
static inline auto two_sum(const float a, const float b) -> float2 {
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

- Initialize flags to a different value and finish prior writes before reusing slots; a peer may not have published when the load executes
- `?:` reads `slots[peer]` after the acquire sees `round` alone, where `select` would evaluate both arms
- `device` buffers and textures are coherent within one threadgroup unless `coherent(device)` or `memory_coherence_device` qualifies them
- Release and acquire operations fail to compile without `mem_flags`
- `access::read_write` textures take `image.fence()` between one thread's write and its next read of the same texel

Neighborhoods fold over a tap index, and the sampler handles edges in place of clamped coordinates:

```metal
template <int... Tap>
static inline auto binomial(const texture2d<half, access::read> image, const int2 p, integer_sequence<int, Tap...>) -> half4 {
    constexpr sampler edge(coord::pixel, address::clamp_to_edge);
    return (... + (image.read(edge, p, int2(Tap % 3 - 1, Tap / 3 - 1)) * half((2 - abs(Tap % 3 - 1)) * (2 - abs(Tap / 3 - 1))))) / 16.0h;
}

[[kernel]] void
blur(texture2d<half, access::read> source [[texture(0)]], texture2d<half, access::write> target [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    target.write(binomial(source, int2(p), make_integer_sequence<int, 9>{}), p);
}
```

Appends reserve a contiguous range per SIMD-group. Initialize the counter, reserve output capacity for all inputs, and consume the result after a barrier:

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

- Whole-group collectives run before divergent branches; reductions inside a branch include active lanes alone
- `threads_per_simdgroup` stays full in a partial SIMD-group, where `simd_sum(1U)` counts the threads that run
- `setThreadgroupMemoryLength:atIndex:` takes lengths in multiples of `16` bytes
- `[[max_total_threads_per_threadgroup(<n>)]]` sets an upper bound; pipeline creation can fail or lower this limit, so read the resulting state
- Grids leave partial threadgroups at their edges, so threads filling shared threadgroup memory stride by `threads_per_threadgroup`
- Lanes waiting on a lock can stall its holder. Prefer separate dispatches with barriers over cross-group spinning

Fragment functions read render attachments through `[[color(N)]]`. Memoryless attachments live only within the render pass:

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
- Entry points take `[[kernel]]`, and helpers `static inline`, `[[visible]]`, or `[[stitchable]]`, under `-Wmissing-prototypes`
- `inline` gives helpers and closures `linkonce_odr` linkage, which can leave them AIR calls with `alloca` captures and enlarge the `.metallib`
- Compile run-time shader sources offline with the same flags in CI, and handle library creation warnings separately from creation failures

GPU cost comparisons diff `__compute` machine code that `metal-tt` translates for the host GPU from a pipeline script:

```bash
jq -n '{libraries: {paths: [{label: "lib", path: "<name>.metallib"}]}, pipelines: {compute_pipelines: [{compute_function: "alias:lib#<kernel>"}]}}' > <kernel>.mtlp-json
xcrun metal-tt -arch "$(xcrun metal-arch)" <kernel>.mtlp-json -o <kernel>.gpu
xcrun metal-objdump -h -s --section=__compute <kernel>.gpu
```

- Translation can inline AIR closure calls and drops unread vector `air.*` lanes and per-iteration texture size queries, so AIR overstates GPU work

Math mode flags (`-fmetal-math-mode`, `MTLCompileOptions.mathMode`) permit these transformations:

| [INDEX] | [PROPERTY]                         | [FAST]                    | [RELAXED]                 | [SAFE]                     |
| :-----: | :--------------------------------- | :------------------------ | :------------------------ | :------------------------- |
|  [01]   | NaN or infinity inputs and outputs | Undefined                 | Preserved                 | Preserved                  |
|  [02]   | Reassociation of compensated sums  | Allowed                   | Allowed                   | Forbidden                  |
|  [03]   | `sin(x)`, `exp(x)`                 | Fast variant by default   | Fast variant by default   | Fast variant by default    |
|  [04]   | Contraction of `a * b + c`         | Allowed across statements | Allowed across statements | Allowed within expressions |

- `-fmetal-math-fp32-functions=precise` (`MTLMathFloatingPointFunctionsPrecise`) selects precise `metal::` math bodies under every math mode
- `#pragma METAL fp math_mode(<mode>)` flags its own function's arithmetic, while called functions keep flags and bodies from their definitions
- Precise `metal::sin`, `exp`, and `powr` stay `air.sin`, `air.exp`, and `air.powr` inside a `math_mode(fast)` function
- Precise `length`, `distance`, and `normalize` rescale against overflow behind magnitude branches, each branch of `length` taking its own `air.sqrt`
- Call `metal::fast::` members where output tolerates their error, as `fast::sqrt` computes `x * rsqrt(x)` with special cases handled
- `fast::sin` and `fast::cos` err up to 2^-13 on [-π, π], `fast::sinpi` and `fast::cospi` up to 2^-13 on [-1, 1], and more beyond
- `fast::atan2` is undefined where either argument is 0
- MSL has `sinpi`, `cospi`, and `tanpi` without inverse π-scaled forms, so an angle in turns is `atan2(y, x) * (0.5F * M_1_PI_F)`
- Under forward-progress rules the compiler can remove side-effect-free infinite loops or hoist non-atomic spin loads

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

Run shader tests under both validation layers, then without them:

```bash
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
    MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 <program>
```

- Compile `.metallib` with `-gline-tables-only` so Shader Validation reports exact `<file>:<line>:<column>` fault locations
- Set validation variables before creating `MTLDevice`, including `MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1` for stderr fault output
- Shader Validation defaults to zero-filling invalid reads and dropping writes; `MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1` stops the program on a report
- `MTL_HUD_ENABLED=1` overlays frame cadence, GPU utilization, and memory residency stats live during interactive profiling

Defects can produce these symptoms without validation:

| [INDEX] | [DEFECT]                                                        | [WITHOUT_VALIDATION]              | [REPORTED_BY]             |
| :-----: | :-------------------------------------------------------------- | :-------------------------------- | :------------------------ |
|  [01]   | Buffer access past its end, inside mapped memory                | Neighbor read or overwritten      | Shader Validation         |
|  [02]   | Buffer access past mapped memory or through a null address      | Read 0, lost write                | Shader Validation         |
|  [03]   | Buffer, texture, or tensor that is not resident                 | Right value, 0, or GPU fault      | Shader Validation         |
|  [04]   | Buffer binding or threadgroup memory length unset               | Null or zero-length memory        | API and Shader Validation |
|  [05]   | `threadsPerThreadgroup` above `maxTotalThreadsPerThreadgroup`   | No thread runs                    | API Validation            |
|  [06]   | Grid past `65535` read through a `ushort` position              | Positions wrap                    | API Validation            |
|  [07]   | Required function constant unset                                | Specialization fails              | Compiler                  |
|  [08]   | Same buffer bound at separate indices with aliasing writes      | Stale reads                       | No guaranteed report      |
|  [09]   | Texture read after write without `fence()`                      | Old texel                         | No guaranteed report      |
|  [10]   | Barrier missing between dependent dispatches                    | Partial or completely stale reads | No guaranteed report      |
|  [11]   | Relaxed atomic flag publishing other memory                     | Stale reads                       | No guaranteed report      |
|  [12]   | Collective in a divergent branch when all lanes must contribute | Only active lanes contribute      | No guaranteed report      |
|  [13]   | Tile load assuming a full threadgroup                           | Unloaded threadgroup memory       | No guaranteed report      |
|  [14]   | `execution_simdgroups<N>` run with wrong SIMD-group count       | Wrong products                    | No guaranteed report      |
|  [15]   | Spin lock contended by lanes of one SIMD-group                  | Holder stalls while lanes spin    | No guaranteed report      |
|  [16]   | NaN or infinity a kernel writes                                 | Spreads through later reads       | No guaranteed report      |

## [06]-[CAPTURES_AND_LOGGING]

Headless GPU captures and shader logs diagnose faults outside Xcode:
1. Launch with `MTL_CAPTURE_ENABLED=1` and create `MTLDevice` before `MTLCaptureManager` (`supportsDestination:` returns `NO` beforehand)
2. Capture to a `.gputrace` URL via `MTLCaptureDescriptor`, wait for completion, stop capture, and inspect buffers offline:

```bash
xcrun gpucapture --program <program> --output <trace>.gputrace
xcrun gpudebug --oneshot -q -t <trace>.gputrace -c "go commands/cb0/ce0/disp0" -c "fetch compute/buf[0] --out <file>.bin"
```

- `gpudebug` writes `--out`-omitted fetches into a temporary directory under `$TMPDIR`; `--oneshot` ignores `-o`
- Kernel `os_log_default` logging needs `-fmetal-enable-logging` and a handler on the `MTLLogState` attached to `MTL4CommandBufferOptions`

## [07]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                  | [CORRECT_FORM]                                                   |
| :-----: | :------------------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | Identical helpers per mutable address space                   | Generic references in Metal 4.1                                  |
|  [02]   | Padded grid and bounds check for independent per-element work | Exact `dispatchThreads:` on devices supporting nonuniform groups |
|  [03]   | Uniform structure declared again in Swift or C#               | Shared C header, generated binding                               |
|  [04]   | `std::is_pod` or `Marshal.SizeOf` as proof of a GPU layout    | `sizeof`, `__builtin_offsetof`, and pipeline reflection          |
|  [05]   | Function constants in a SwiftUI `[[stitchable]]` function     | Coefficient argument, as `Shader` sets no constant               |
|  [06]   | Device record copied by value into a helper testing it first  | `const device T&`, which loads each field where read             |
