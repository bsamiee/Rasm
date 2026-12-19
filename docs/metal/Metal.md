# Metal

## Stencil dataflow and fusion

A stencil’s reusable operation is its tap algebra. Texture format, extended boundary conditions, coordinate space, and launch geometry belong at the invocation boundary.

```metal
#include <metal_stdlib>

template <int Offset, typename Sample>
static inline float4 binomial_tap(Sample read, int2 pixel, int2 axis) {
    constexpr float weight = Offset == 0 ? 0.5f : 0.25f;
    return weight * read(pixel + Offset * axis);
}

template <typename Sample, int... Offsets>
static inline float4 binomial(
    Sample read, int2 pixel, int2 axis, metal::integer_sequence<int, Offsets...>)
{
    return (binomial_tap<Offsets>(read, pixel, axis) + ...);
}

[[kernel]] void blur_horizontal(
    metal::texture2d<half, metal::access::read> source [[texture(0)]],
    metal::texture2d<half, metal::access::write> destination [[texture(1)]],
    uint2 id [[thread_position_in_grid]])
{
    const uint2 size(destination.get_width(), destination.get_height());
    if (metal::any(id >= size)) {
        return;
    }

    const int2 last = int2(source.get_width(), source.get_height()) - 1;
    const auto read = [&](int2 at) -> float4 {
        const int2 addressed = metal::clamp(at, int2(0), last);
        return float4(source.read(uint2(addressed)));
    };
    const float4 value = binomial(
        read, int2(id), int2(1, 0), metal::integer_sequence<int, -1, 0, 1>{});
    destination.write(half4(value), id);
}
```

Use nonempty source and destination textures of the same dimensions, with different backing storage, formats compatible with the declared access, and representable signed coordinates. The fold expression expands three compile-time taps. For a single channel in row `[0, 4, 8, 12]`, the left pixel samples `[0, 0, 4]` with weights `[0.25, 0.5, 0.25]` and produces `1`. Interior pixel 1 samples `[0, 4, 8]` and produces `4`. The right edge mirrors the reasoning and produces `11`. All arithmetic up to the destination conversion is FP32. The output rounds to FP16.

The concrete callable type lets the compiler inline addressing into each static tap. Reference captures remain valid until the entry point returns. A callable factory can return a closure with value captures. A specialization of 37 taps emits 37 expanded expressions and increases potential code size and pressure on live registers. Large dynamic supports favor a bounded recurrence with an invariant sample policy.

Folds associate in their declared direction. The right fold `(tap + ...)` combines three terms as `tap0 + (tap1 + tap2)`. A left fold with an explicit `float4(0)` uses a distinct grouping and handles an empty pack by returning the identity. In exact arithmetic the groupings agree. In floating-point both the source grouping and compiler math mode can affect the sum. State whether the contract needs a fixed grouping, bounded error, or another accuracy measure. [MSL C++ subset and compiler options](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

A two-dimensional separable blur runs a horizontal pass and a vertical pass. The three-tap example uses six tap evaluations per output across both passes, compared with nine in a direct 3×3 stencil. It also writes and reads one full intermediate. At small radii the intermediate can dominate total traffic. A cooperative threadgroup tile can load a halo and reuse it locally, or the direct 3×3 variant can exploit the texture cache. Demand an account of bytes and reuse before asking for fusion. On MSL 4.1 an eligible read overload can apply clamp-to-edge to integer coordinates and offsets. The explicit clamping above keeps the addressing rule visible and serves as a portable baseline. [MSL 4.1 additions and texture functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

### Predicated computation and selective access

`test ? load() : fallback` evaluates one arm. Use it when accessing memory depends on a range or availability predicate. `metal::select(a, b, mask)` takes already evaluated operands and selects `b` where the mask is true. It works well for choosing separately valid numerical components. `metal::mix(a, b, weight)` denotes interpolation when `weight` is numerical. A divergent ternary that encloses expensive sampling can still make a SIMD group execute both paths serially for different active lanes. Masked arithmetic can still issue all expensive operations. Ask about input coherence and measured cost for the actual distribution.

### Closures, generic call operators, explicit exports

| Syntax | Consequence |
|---|---|
| `[&](int2 p) { ... }` | Default reference capture. The stencil lambda borrows the texture handle and extent during the synchronous helper call. Returning references into a dead frame leaves dangling captures. |
| `[read, center](auto i) { ... }` | By-value captures and generic call operator. Each argument type instantiates the operator. A copied pointer or handle preserves its address and storage relationship. The host owns the resource. |
| `[storage = source]` | Init-capture creates a named closure field initialized with a pointer value. Its lifetime is independent of the pointer variable’s storage. |
| `const auto [sum, squared] = record` | C++17 structured binding decomposes the returned aggregate. These names designate subobjects of the materialized value. |
| `template <typename T, int... I>` | Type and non-type parameters vary representation and static coordinates. C++17 `if constexpr` discards the unselected dependent branch at instantiation. |
| `(... + expressions)`, `(expressions + ...)` | Left and right unary folds over a pack. Tree shape matters in FP arithmetic. A binary fold supplies an identity when empty packs are legitimate. |
| `template [[host_name("entry")]] kernel void ...;` | Explicit instantiation emits a named shader export. MSL 2.2 added templated qualified functions and `host_name`. |
| `template <> ...` | Explicit specialization supplies a different implementation for a concrete template argument set. Explicit instantiation emits the existing implementation. |
| `if constexpr` versus `[[function_constant(i)]]` | A template-level condition controls C++ types and static storage shape. A function constant arrives after front-end type formation and can prune supported resource bindings and instructions. |

[MSL sections 1.5 and 5.1.10–12](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12), [Named qualified templates and annotations](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=132).

This family specializes the storage representation. A returned closure turns the producer into a moment pair. Both exports share a reduction shape and partial-result ABI. The SIMD collective stays in the entry point, outside user-selected or potentially divergent callables.

```metal
#include <metal_stdlib>

struct Moments {
    float sum;
    float squared;
};

template <typename Read>
static inline auto centered(Read read, float center) {
    return [read, center](auto index) {
        const float x = read(index) - center;
        return Moments{x, x * x};
    };
}

template <typename Encoded>
[[kernel, user_annotation("moments")]] void local_moments(
    const device Encoded* source [[buffer(0)]],
    device Moments* result [[buffer(1)]],
    constant float& center [[buffer(2)]],
    uint at [[thread_position_in_grid]],
    uint group [[threadgroup_position_in_grid]],
    uint subgroup [[simdgroup_index_in_threadgroup]],
    uint stride [[dispatch_simdgroups_per_threadgroup]])
{
    const auto read = [storage = source](uint i) { return float(storage[i]); };
    const auto [sum, squared] = centered(read, center)(at);
    const float2 combined = metal::simd_sum(float2(sum, squared));
    if (metal::simd_is_first()) {
        result[group * stride + subgroup] = {combined.x, combined.y};
    }
}

template [[host_name("moments_half")]] kernel void local_moments(
    const device half*, device Moments*, constant float&, uint, uint, uint, uint);
template [[host_name("moments_float")]] kernel void local_moments(
    const device float*, device Moments*, constant float&, uint, uint, uint, uint);
```

Use a nonempty exact grid and allocate `groups × dispatch SIMD groups per group` result slots. Consume only slots written by active subgroups, or use uniform groups with identity padding and fill every slot. Centering at a nearby supplied scalar reduces cancellation. To derive variance combine count and both moments with a declared FP accumulation order. A factory capturing `[&]` inside `centered` would borrow that call’s local `read` and `center`. The returned closure uses value captures for both.

## Specialization and linkage

| Phase | Mechanism | Good fit |
|---|---|---|
| Compile source | Template type or non-type parameter, `constexpr`, `if constexpr`, explicit instantiation | Element representation, unrolled tap count, tile role, accumulator type |
| Link Metal code | Visible or stitchable function, dynamic library, stitch graph | Reusable shader family or host-composed operation graph |
| Create specialized function and pipeline | `[[function_constant(i)]]`, `MTLFunctionConstantValues` | Optional normal map, modes with distinct numerical kernels, uniform alignment predicates |
| Encode work | Uniform record, argument table, dispatch geometry, sampler state | Image extent, exposure, resource assignment, threadgroup dimensions |
| Execute work | Tag, bounds predicate, sampling value, visible-function table index | Material or data choice that differs across invocations |

### Pipeline variants with different obligations

A material can run with a base texture and an optional linear detail texture. Specialize the decision, then require the detail binding for exactly the variant that samples it.

```metal
#include <metal_stdlib>

constant bool use_detail [[function_constant(0)]];

struct MaterialInput {
    float4 position [[position]];
    float2 uv;
};

[[fragment]] half4 sample_material(
    MaterialInput in [[stage_in]],
    metal::texture2d<half> base [[texture(0)]],
    metal::texture2d<half> detail [[texture(1), function_constant(use_detail)]],
    metal::sampler linear_sampler [[sampler(0)]])
{
    const half4 albedo = base.sample(linear_sampler, in.uv);
    return use_detail
        ? half4(albedo.rgb * detail.sample(linear_sampler, in.uv).rgb, albedo.a)
        : albedo;
}
```

With `use_detail` false the binding contract consists of texture zero and sampler zero. With it true the fragment also requires texture one. A base value `(0.6, 0.4, 0.2, 1)` times detail RGB `(0.5, 1, 0.25)` produces approximately `(0.3, 0.4, 0.05, 1)`. The optional binding is a benefit of specialization in addition to eliminating a branch. Feed the host’s binding code the same variant value that specialized the function. Keep the variant in the cache key alongside the device or device-scoped cache, library identity, stage entry points, render attachment formats, sample count, vertex layout, and pipeline-affecting descriptors. Restrict the variant vocabulary to useful combinations and share in-flight compilation for the same key. [Apple function specialization sample](https://developer.apple.com/documentation/Metal/using-function-specialization-to-build-pipeline-variants), [MSL function constants](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=164).

```swift
import Metal

func materialFragment(
    library: any MTLLibrary,
    detail: Bool
) throws -> any MTLFunction {
    var enabled = detail
    let values = MTLFunctionConstantValues()
    values.setConstantValue(&enabled, type: .bool, index: 0)
    return try library.makeFunction(name: "sample_material", constantValues: values)
}
```

A **stitch graph** takes input nodes and typed function calls, then produces a new visible function. For example, a host can configure `decode → grade → encode` with compatible signatures and compile the resulting graph once per material graph. The stages of that graph are shader function calls, while a render graph orders commands and resources. SwiftUI also uses `[[stitchable]]` to expose shader functions under its modifier-specific signatures. [Apple function stitching](https://developer.apple.com/documentation/metal/mtlfunctionstitchinggraph), [SwiftUI shader effects](https://developer.apple.com/documentation/swiftui/view-graphics-and-rendering).

A **visible function table** instead allows runtime selection from compatible functions. Put the function’s address in a table derived from the pipeline, pass the table as a shader resource, and call the entry via a typed `visible_function_table<Signature>`. In MSL the signature describes arguments, result, and any address spaces. A table index can be an encoded material ID. The pipeline must link the functions, the host must populate the entries a dispatch can reach, and residency still applies. For uniform material batches, sorted draw groups or a specialized pipeline can allow inlining and more coherent execution. For per-hit choice in a ray traversal or a highly configurable graph, a table can preserve expression-level composition while keeping the implementation modular. There is also a distinct **intersection function table** whose entries conform to ray-tracing stage contracts. A resource argument table binds data and handles. It has a separate job from both function-table types. [Visible function table API](https://developer.apple.com/documentation/metal/mtlvisiblefunctiontable), [Compute-pass shader functions](https://developer.apple.com/documentation/metal/compute-passes).

### Library and pipeline lifetimes

A source file can compile offline to AIR and link into a `.metallib`. Loading a library supplies functions to pipeline creation. Pipeline compilation or specialized linking can still do material work at runtime. Metal binary archives prebuild or cache relevant GPU pipeline binaries, and Metal 4 adds `MTL4Compiler`, its task configuration, and related archive tools. A Metal dynamic library is a reusable code library for eligible shader linkage. An archive or library is an input to the pipeline, while the pipeline state is the object the encoder runs. Record the compile options, stage, variants, and architecture when reporting archive coverage. [Metal binary archives](https://developer.apple.com/documentation/metal/metal-binary-archives), [Metal 4 core API](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api).

Template export is useful when fixed resource kinds or types change. For example a generic accumulator implementation can specialize for `half` and `float`, and explicitly instantiate named kernel entry points with `[[host_name("...")]]`. A template body with no exported instantiation supplies helpers to other shaders. Keep host-visible names stable where the application treats them as ABI, and derive the variants from the type, tiling, or feature parameters that really change the executable.

## Stage ABI and address spaces

| Syntax | Read it as | Who makes it work |
|---|---|---|
| `[[kernel]]`, `[[vertex]]`, `[[fragment]]` | Export an entry point for a specific stage | The compiler checks its stage interface. The host creates and binds a matching pipeline. |
| `[[buffer(i)]]`, `[[texture(i)]]`, `[[sampler(i)]]` | A slot within a binding kind | The host supplies the matching resource or argument-table entry. Buffer zero and texture zero are different slots. |
| `[[id(i)]]` | A member ID in an argument buffer | The member’s encoding and resource declaration must match the host encoding. |
| `[[threadgroup(i)]]` | A dynamic threadgroup allocation slot | The host requests the bytes. The shader accesses memory qualified `threadgroup`. |
| `[[stage_in]]` | Data delivered by the graphics pipeline | A vertex descriptor or rasterizer supplies the input, depending on the stage. |
| `[[attribute(i)]]` | A vertex attribute location | Vertex fetch uses the corresponding format, buffer index, offset, stride, and step function. |
| `[[position]]` | Clip-space position at vertex output or raster position at fragment input | Rasterization converts between the two stages. |
| `[[color(i)]]`, `[[depth(any)]]` | Render attachment result and depth semantics | The pipeline and render pass specify attachment formats and load and store actions. |
| `[[thread_index_in_simdgroup]]` | Lane index in this SIMD group | Execution geometry supplies it. A lane ID alone gives no device-memory index. |
| `[[threads_per_threadgroup]]`, `[[simdgroups_per_threadgroup]]` | Geometry of this threadgroup | Use actual edge-group values for cooperative loads. |
| `[[dispatch_threads_per_threadgroup]]`, `[[dispatch_simdgroups_per_threadgroup]]` | Nominal launch geometry from encoding | Use nominal width for fixed per-group stride. The active group count can alias earlier output at a partial edge. |
| `[[threads_per_simdgroup]]` | Nominal SIMD width | `simd_sum(1u)` counts actual participants. The older `[[thread_execution_width]]` attribute is deprecated in MSL 3. |
| `[[user_annotation("...")]]` | MSL 4 reflection metadata on a qualified function | The host reads `MTLFunction.userAnnotation`. Instantiations inherit or override it. |
| `[[host_name("...")]]` | Export a chosen name for a function or specialization | The host loads that exact public name from the library. |
| `[[max_total_threads_per_threadgroup(N)]]` | Declare an upper bound on threadgroup size | The compiler can plan around the bound. The host still chooses a legal launch shape. |
| `constant bool x [[function_constant(0)]]` | A specialization input named `x` with index zero | The host sets a constant of the declared type, then creates the function and pipeline variant. |

Address spaces are part of the type contract. `thread` stores a private object, often in registers if allocation permits. `threadgroup` allows cooperating lanes in one group to access shared scratch. `device` addresses GPU-accessible storage. `constant` supplies read-only storage suited to values many invocations read. `const device T*` prevents writes through a device pointer. `constant T&` refers to an object in the constant address space. An ordinary generic helper reference can bind a `thread`, `threadgroup`, or `device` object where the language allows it. For constants, use a by-value argument or an explicit constant reference. Rendering and ray tracing add specialized spaces including `object_data` and `ray_data`. [MSL address spaces and stage functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=120).

**Entry-point disjointness** is a language contract. Separate `device` buffer arguments cannot overlap. Host barriers cannot legalize overlapping arguments within that call. An in-place map exposes one writable buffer and derives reads and writes from it. Overlapping inter-lane accesses still require algorithmic ordering. Global bindings, available under specific MSL 3.1 and 3.2 linkage rules, have different alias semantics and require explicit binding indices. The entry-point ABI rejects `size_t` and `ptrdiff_t` as parameter values or members of parameter records. Use them internally for wide indexing. [MSL `5.2 function arguments and variables](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=134).

`metal::uniform<T>` from `<metal_uniform>` conveys a draw- or dispatch-uniform arithmetic or vector value. A texture array lookup by an invariant material index can use that information. Applying the type to `primitive_id` or a lane-dependent index violates the uniformity contract. Values that vary by SIMD group still vary across the dispatch. `device uniform<int>*` points to uniform-valued elements. A uniform wrapper over a device pointer is outside the type's domain. [MSL `2.14 uniform types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=57).

## Execution model and availability

An executable is specific to the intersection of **MSL revision**, **target OS and platform**, **host API generation**, **device feature**, and **pipeline configuration**. A successfully compiled library can contain an entry point the selected device cannot turn into a legal pipeline. A legal pipeline can still reject a dispatch whose geometry violates its required threadgroup shape.

| Dimension | Exact boundary |
|---|---|
| Xcode 27.3 | Public release build `27C47`, macOS SDK 27.3, released December 14, 2026. |
| MSL 4.1 | Released specification dated June 4, 2026. `MTLLanguageVersion4_1` and `-std=metal4.1` target the documented OS 27 generation across macOS, iOS, iPadOS, tvOS and visionOS with Apple silicon. The preprocessor revision is `__METAL_VERSION__ == 410`. |
| MSL 4.0 | SDK declares `MTLLanguageVersion4_0` on macOS and iOS 26.0. MSL 4 uses a restricted C++17 grammar. |
| MSL 3.2 | iOS 18, macOS 15 and visionOS 2 generation. Introduced lambdas and device coherence on Apple silicon. Earlier MSL revisions use the C++14 subset. |
| macOS 27.4 beta | Apple posted build `26D5036g` on December 15. An OS beta and a new MSL revision need separate release evidence. |
| `MTLGPUFamilyMetal4` | Query `supportsFamily(.metal4)` for the programming model. This family spans several hardware generations. |
| `MTLGPUFamilyApple7` | A14 and M1. Apple-family minimum for SIMD reductions, SIMD matrix operations, mesh shading, and Metal 4 tensors and argument tables. |
| `MTLGPUFamilyApple8` | A15, A16 and M2. Adds Apple-family guarantees including SIMD shift-and-fill and sparse depth/stencil, subject to the feature table’s resource notes. |
| `MTLGPUFamilyApple9` | A17 Pro, A18, M3 and M4. Apple-family minimum for address-driven acceleration-structure builds, 64-bit atomics, and indirect mesh draw arguments. |
| `MTLGPUFamilyApple10` | A19 and M5. Adds sampler LOD bias and min/max reduction support. Check the TensorOps operator/type table for accelerated cases. |
| `MTLGPUFamilyApple11` | M6 in the October 23, 2026 family table. Adds the listed three-channel RGB pixel formats. Query the precise per-format access. |
| Device property overrides | `supportsBCTextureCompression`, `supports32BitFloatFiltering`, and `supportsPlacementSparse` cover cases whose availability varies within a numbered family. |
| `threadExecutionWidth` | Pipeline-level SIMD width. Read it after compilation and derive launch shape from it. |
| `requiredThreadsPerThreadgroup` | Exact required shape where set. Cooperative tensor operations can make the descriptor property mandatory. |
| `staticThreadgroupMemoryLength` | Pipeline-reported statically allocated group bytes. Budget this together with dynamic allocations against the device limit. |

[Xcode 27.3 release](https://developer.apple.com/news/releases/release-20261214h), [macOS 27.4 beta release](https://developer.apple.com/news/releases/release-20261215d), [MSL revision](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12), [October 2026 Metal feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=2), [Device capability detection](https://developer.apple.com/documentation/metal/detecting-gpu-features-and-metal-software-versions).

Metal 4.1 introduces caller-controlled placement `new` in existing storage, floating conversion rounding policy, `interleave` and `deinterleave`, new integer-coordinate texture reads, intersection `function_id`, block-scaled multi-plane tensors, and ordered atomics and barriers. Language features and family features remain independent. The specified C++ subset omits dynamic allocation and deallocation, RTTI, inheritance, virtual dispatch, exceptions, and `noexcept`. Lambda expressions are available since MSL 3.2. Recursive compute function calls are specified from MSL 2.4, subject to execution and stack costs. A variable-iteration recurrence encoded as a self-call can still lower to an actual call. Inspect the emitted IR before assuming elimination. [MSL 4.1 changes and restrictions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

## Resource identity and ABI

Every cross-boundary record has two contracts. One maps names and units to values. The other maps those values to bytes. For buffer element lists, **alignment** constrains where an element can begin, **size** describes its representation, and **stride** gives the distance between successive elements. A vertex `MTLVertexDescriptor` can decode a packed attribute into a shader `float3`. A shader pointer declared `device float3*` indexes at the language’s stride for `float3`. Those routes can load the same logical coordinates from different storage layouts.

| Shader representation | Byte consequences | Host interpretation |
|---|---|---|
| `float3` | Size 16, alignment 16 | Use the platform SIMD representation or an explicit compatible declaration. |
| `packed_float3` | Size 12, alignment 4 | Useful for tightly packed triplets. Construct a working `float3` after loading. |
| `float4` | Size 16, alignment 16 | Four scalars can have the same size and a different aggregate alignment. Match the actual binding and enclosing struct. |
| `float3x3` | Three 16-byte columns, 48 bytes | Convert 9 contiguous row-major floats before using a native matrix declaration. |
| Fixed-width `uint` field | 4 bytes in MSL | Use a matching `uint32_t` or Swift `UInt32`. `Int` on a 64-bit host has a different width. |
| `texture2d<half>` | A shader handle with typed return values | Texture pixel format, resource usage, sampler and view determine what storage and conversion the GPU uses. |

If a C-compatible shared header declares a record with `simd_float4 center_and_radius` followed by `uint32_t group` and three explicitly named 32-bit fields, the vector occupies bytes 0–15, the group occupies bytes 16–19, and the record has room through byte 31. A Swift `SIMD3<Float>` followed by a scalar warrants particular care when combined with Swift’s native struct layout. Prefer importing a single shared declaration before proliferating manual mirror structs. When binding a dynamic range, derive the slice offset from its alignment and element stride. [MSL scalar, vector and packed layouts](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=24), [Apple SIMD framework](https://developer.apple.com/documentation/simd).

**Array of structures** keeps one entity’s fields together. **Structure of arrays** lets adjacent lanes load adjacent same-kind values. If a culling pass only reads sphere centers and radii, a separate array of `float4` spheres avoids reading matrices, IDs, and material data it never uses. A later shading pass may prefer a record with related color values together. An **array of structures of arrays**, or AoSoA, packs small local blocks when both access patterns matter. Account for actual access transactions and reuse. A narrower byte count improves throughput when the workload is bandwidth limited and those bytes reach memory.

### Binding, residency, ownership, and visibility

These are four distinct responsibilities.

1. **Binding** associates a slot with an address or handle and any required offset.
2. **Residency** makes the backing allocations accessible to the GPU for the interval of use.
3. **Ownership** keeps those objects and slices alive and prevents premature recycling.
4. **Visibility and ordering** let the next operation observe the intended writes.

In an older encoder, calls such as `setBuffer(_:offset:index:)` populate binding slots. An **argument buffer** is a buffer laid out to hold shader resource references, often as a structure with members marked `[[id(i)]]`. The host can encode it through `MTLArgumentEncoder`. On supported Tier 2 systems Apple also specifies a direct representation using buffer GPU addresses and other resource IDs. Indirect resources still have declaration and residency obligations. A Metal 4 **argument table** is a host object created from a descriptor that holds buffer slots, texture slots and sampler slots. The application sets addresses or resource IDs and attaches the table to the appropriate encoder stages. An argument-table buffer slot can point to a buffer whose payload is itself an argument buffer. [Apple argument buffers](https://developer.apple.com/documentation/metal/improving-cpu-performance-by-using-argument-buffers), [Metal 4 argument tables](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api).

A Metal 4 compute submission adds resources or their backing allocation to a committed residency set. Attach a queue-level set for persistent resources or assign a set to the command buffer for its work. Retain storage, tables and pipelines for their required lifetimes and keep an upload buffer's referenced bytes intact until completion. A table can snapshot binding entries at encode time while the allocations at the bound addresses remain live data. Rewriting bytes at a recorded address early can still change an older command’s inputs. A drawable has its own presentation and residency lifecycle. [Apple residency sets](https://developer.apple.com/documentation/Metal/simplifying-gpu-resource-management-with-residency-sets), [Metal 4 core API](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api).

### Per-allocation storage modes

| Storage | What it permits | Typical lifetime |
|---|---|---|
| Shared | CPU and GPU can access an allocation. Sequence cross-processor reads and writes. | Upload rings, readback, and suitable unified-memory data |
| Private | GPU accesses storage. Upload and read back through mapped staging resources and GPU copies as needed. | GPU-produced intermediates and long-lived GPU data |
| Managed, where supported | CPU and GPU representations use explicit synchronization. Mark modified CPU ranges for applicable buffers and synchronize GPU-written resources before CPU reads. | Compatibility paths on GPUs and systems with managed storage |
| Memoryless | Eligible render attachments can exist in tile memory for the pass. | Transient depth or multisample attachments when only the resolve needs storage |
| Heap suballocation | Several resources can share a larger allocation, and aliased lifetimes can reuse a range. | Resource pools and transient graph allocations |

Two texture objects can view the same root storage. One buffer can back multiple overlapping slices. A placement heap can assign two allocations the same address range at different times. Compare root allocation and touched ranges or texture subresources. Distinct object identities alone fail to capture an overlapping mip, array layer, or byte interval. For example if passes read and write ranges `[0, 256)` and `[128, 512)` of a shared root, bytes 128–255 need ordering even when the two records report different handles. Heap aliasing also requires the API’s storage reuse and visibility contract. [Apple resource fundamentals](https://developer.apple.com/documentation/metal/resource-fundamentals), [Storage modes for Apple GPUs](https://developer.apple.com/documentation/metal/choosing-a-resource-storage-mode-for-apple-gpus), [Resource synchronization](https://developer.apple.com/documentation/metal/resource-synchronization).

## Submission and visibility

A dispatch’s logical extent and the number of scheduled invocations are distinct. `dispatchThreadgroups` supplies the number and dimensions of uniform groups. `dispatchThreads` supplies an exact grid and can yield a shorter edge group on hardware with nonuniform dispatch. For tiled matrix multiplication and cooperative scratch loads, uniform groups plus identity-filled tails preserve collective participation. For independently mapped outputs use a precise grid or predicate each access before the first load. Integer division for ceil grid sizes should avoid overflow and an empty dimension should skip encoding. [Apple compute grid sizing](https://developer.apple.com/documentation/metal/calculating-threadgroup-and-grid-sizes).

| Metal 4 recording object | Lifetime rule |
|---|---|
| `MTL4CommandQueue` | Submits recorded work. Consecutive work can overlap. Same-queue submission order alone leaves relevant memory hazards unresolved. |
| `MTL4CommandBuffer` | Begin with an allocator, record passes, end, commit. The command buffer can begin again after submission using appropriate storage. |
| `MTL4CommandAllocator` | Owns recorded command memory. Reset after the GPU is finished with previous users. |
| `MTL4CommitOptions` | Feedback handlers observe errors and execution timestamps. Overlapping submission intervals are unsuitable as additive stage times. |
| `MTL4ArgumentTable` | Set addresses and resource IDs for subsequent draws or dispatches. Encoded commands preserve their binding snapshots while bytes remain shared storage. |
| `MTLResidencySet.commit()` | Publishes membership. A persistent queue set can be independent of a per-submission set. Remove live allocations only after their final dependent access. |
| `MTL4CommandEncoder` | Scope of an intrapass barrier. A dependency across encoders belongs to a queue barrier or fence. |
| Frame ticket | Owns the allocator, staging slices and transient references until completion. A canceled CPU consumer may stop waiting while the submitted GPU work still owns them. |

[Metal 4 recording](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api), [Residency sets](https://developer.apple.com/documentation/Metal/simplifying-gpu-resource-management-with-residency-sets).

An execution dependency says which work must finish before another operation starts. A memory dependency says which writes the observer must be able to see. A correct GPU pass design often needs both. Derive dependencies from **read after write**, **write after read**, and **write after write** conflicts on the same storage. Independent reads can overlap. Read-once data and read-only binding tables should remain as independent as their actual resources permit.

| Dependency scope | Primitive | Example |
|---|---|---|
| Same SIMD group | `simd_sum`, shuffle or broadcast for register exchange. `simdgroup_barrier` when the relevant shared memory needs ordering. | A subgroup computes lane ranks for selected particles. |
| One threadgroup | `threadgroup_barrier` with the appropriate memory flags | A tile loader writes threadgroup scratch, then all invocations read neighboring values. |
| Across groups within a dispatch | Target-supported atomic protocol, or restructure as dependent dispatches | A counter assigns addresses. A later dispatch consumes the resulting list. |
| Dispatch-to-dispatch in one Metal 4 pass | Intrapass barrier with producing stages, consuming stages, and visibility | A compute dispatch writes a buffer used by a later compute dispatch in that encoder. |
| Pass-to-pass on a Metal 4 queue | Fence for a known pair, or producer or consumer queue barrier by stage | A producer writes a scratch texture and the next render pass samples it. |
| Separate Metal 4 queues | `MTLEvent` or `MTLSharedEvent` as applicable | An async compute queue finishes before a render queue reads its result. |
| GPU to CPU or shareable synchronization | Completion or `MTLSharedEvent` and any storage-mode-specific transfer | Recycle a shared upload range or read a result after completion. |

Inside one Metal 4 compute encoder, two dependent dispatches can surround this call:

```swift
encoder.barrier(
    afterEncoderStages: .dispatch,
    beforeEncoderStages: .dispatch,
    visibilityOptions: .device
)
```

The barrier belongs after encoding the producer dispatch and before encoding the consumer dispatch. A producer-based queue barrier in the producing pass orders specified later stages. A consumer-based queue barrier in the consuming pass waits for specified earlier stages. A fence connects the passes at a more explicit update and wait pair. A texture written in a fragment stage on a tile-based deferred GPU needs a separate render pass when the consumer requires the whole prior fragment stage to finish, with a suitable dependency across the pass boundary. Use a tile-local mechanism when the consumer only requires the current tile. Apple documents built-in ordering for specific operations including tile operations, draws, attachments and legacy tracked resources. Scope any reliance on those rules to that command model. Metal 4 queues do not perform legacy resource hazard tracking on your behalf. [Resource synchronization](https://developer.apple.com/documentation/metal/resource-synchronization), [Intrapass barriers](https://developer.apple.com/documentation/metal/synchronizing-stages-within-a-pass), [Producer barriers](https://developer.apple.com/documentation/Metal/synchronizing-passes-with-producer-barriers), [Fences](https://developer.apple.com/documentation/metal/synchronizing-passes-with-a-fence).

### Publication is a narrower problem

One lane can reserve an index with a relaxed atomic increment. The operation makes the counter update atomic. If the lane then writes a value to the reserved slot, observing the increment does not establish that the slot value is ready. The simplest bounded design is to consume the whole buffer in an ordered subsequent dispatch. A producer-consumer protocol within a dispatch needs a distinct publication flag and a compatible memory model.

MSL 4.1 supplies acquire and release options for relevant atomics and barriers, with memory flags and supported coherence attributes. For example one producer can write a record, then release-store a ready generation through a `coherent(device)` device atomic with a device memory flag. An acquire load that observes that particular publication can then read the coherent record, assuming no competing write or recycling. Invocations in different threadgroups have no general scheduling guarantee that makes a spin loop a device-wide rendezvous. A consumer that encounters an unpublished generation can report “not ready” and let the host schedule later work. Prefer a pass boundary for algorithms that need all groups to publish. [MSL 4.1 memory-order additions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

**Raster-order groups** provide another narrow ordering scope. They apply to specified operations over the relevant fragment locations. Framebuffer fetch and imageblocks can use attachment or tile-local values. Those are graphics-specific mechanisms with stage and GPU-family requirements. They cannot replace a general operation on a compute buffer or a dependency between independent render passes. The same reasoning applies to a texture `fence()` for particular read/write sequencing through one handle in an invocation. Match the primitive to the observer and storage in question. [MSL texture functions and raster order](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf), [Order-independent transparency sample](https://developer.apple.com/documentation/Metal/implementing-order-independent-transparency-with-image-blocks).

## SIMD algebra and stable scatter

**SIMD-group operations** communicate among active invocations. The distinction between the nominal group width and the participants in a masked block determines correctness. An invocation ID within the group is a hardware lane number. Its compacted index is a prefix count. A mask with live lanes 0, 3, and 7 has three participants even though its highest active lane is 7. [MSL SIMD-group functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=221), [Apple GPU feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=4).

| Operation | Contract and use |
|---|---|
| `simd_is_first()` | Elects the first active lane. In a divergent block this can differ from absolute lane zero. |
| `simd_ballot(p)` | Votes into a lane mask. Preserve the distinction between a mask and population count. |
| `simd_sum(uint(p))` | Computes predicate population among the current participants. Apply before branch divergence for full participating lanes. |
| `simd_prefix_exclusive_sum(uint(p))` | Gives a stable rank to each selected lane. Inactive lanes do not contribute. |
| `simd_prefix_inclusive_sum` | Includes the calling lane, useful for running sums but assigns one to the first selected lane. |
| `simd_shuffle` | Exchanges registers by lane index. Ensure the source lane exists and participates. |
| `simd_shuffle_xor` | Butterfly exchange when the mask, topology, and active source contract permit it. |
| `simd_broadcast_first` | Distributes the first active lane's value, such as one atomic reservation, to the participating group. |
| `simd_min`, `simd_max` | Carry extrema in registers. Supply explicit validity or identities when padding. |
| `quad_shuffle`, `quad_broadcast` | Exchange within a narrower quad. Fragment derivatives depend on a compatible quad and control flow. |
| `simdgroup_barrier` | Synchronizes participating threads at group scope with the requested memory flags. A register shuffle and a memory fence have distinct effects. |

The following kernel computes tile-local ranks and totals. Use a full, uniform one-dimensional threadgroup whose width is a multiple of the pipeline’s SIMD width. Bound the number of SIMD groups per threadgroup by that width so the first SIMD group can scan their totals. Bind dynamic threadgroup scratch for one `uint` per group, rounding its allocation up to the host API's 16-byte multiple. Input, local ranks, and tile totals occupy separate storage.

```metal
#include <metal_stdlib>

struct Particle {
    packed_float3 location;
    float mass;
};

[[kernel]] void particle_ranks(
    const device Particle* particles [[buffer(0)]],
    device uint* ranks [[buffer(1)]],
    device uint* totals [[buffer(2)]],
    constant uint& length [[buffer(3)]],
    threadgroup uint* group_base [[threadgroup(0)]],
    uint index [[thread_position_in_grid]],
    uint tile [[threadgroup_position_in_grid]],
    uint group [[simdgroup_index_in_threadgroup]],
    uint groups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]])
{
    const uint active = index < length ? uint(particles[index].mass > 0.0f) : 0u;
    const uint local_rank = metal::simd_prefix_exclusive_sum(active);
    const uint group_count = metal::simd_sum(active);
    if (metal::simd_is_first()) {
        group_base[group] = group_count;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (group == 0) {
        const uint count = lane < groups ? group_base[lane] : 0u;
        const uint base = metal::simd_prefix_exclusive_sum(count);
        const uint total = metal::simd_sum(count);
        if (lane < groups) {
            group_base[lane] = base;
        }
        if (lane == 0) {
            totals[tile] = total;
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (index < length) {
        ranks[index] = active ? group_base[group] + local_rank : 0xffffffffu;
    }
}

[[kernel]] void scatter_particles(
    const device Particle* particles [[buffer(0)]],
    const device uint* ranks [[buffer(1)]],
    const device uint* tile_bases [[buffer(2)]],
    device Particle* output [[buffer(3)]],
    constant uint& length [[buffer(4)]],
    uint index [[thread_position_in_grid]],
    uint tile [[threadgroup_position_in_grid]])
{
    const uint rank = index < length ? ranks[index] : 0xffffffffu;
    if (rank != 0xffffffffu) {
        output[tile_bases[tile] + rank] = particles[index];
    }
}
```

An ordered exclusive scan of `totals` supplies `tile_bases`; the scatter must use the same tile partition as the ranking pass. A large summary array can recurse through the same two-level scan structure over `uint` counts, propagating scanned block bases down to individual summaries. Use a sufficiently wide integer range for total count, index arithmetic, and the sentinel. Every padded lane contributes zero, including lanes that do no output store. Returning before the first barrier strands their peers.

For tile populations `[3, 0, 2, 1]`, tile bases are `[0, 3, 3, 5]`. The third tile has two surviving source positions with ranks `0, 1`; it writes indices `3, 4` regardless of which threadgroup the GPU schedules first. The final count is `6`. A per-SIMD atomic reservation trades the summary scan for one relaxed append per active SIMD group and an unspecified cross-group order. It cannot supply the same stable sequence. For expensive payloads, scatter indices and gather payloads only when the consumer requires a packed record. For low selectivity, compacting first often helps. For high selectivity, an extra rank buffer and scatter can cost more than direct consumption. This same partition scheme can implement a stable radix pass with per-digit local ranks and scanned digit totals. [MSL SIMD operations](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf).

## Persistent work and publication

A persistent grid pulls tasks from a work source instead of launching one hardware group per logical work item. Use it for variable-length work where static assignment strands GPU time, and account for scheduling cost, hot atomics, queue closure, and backpressure. A **grid-stride loop** instead walks fixed disjoint indices known at dispatch. It avoids the shared task allocator and is suitable for regular balanced workloads. For transient tasks choose the launch granularity from the useful parallelism rather than lifetime optimization.

| MSL or SDK control | Contract |
|---|---|
| `[[forward_progress_usage(automatic)]]` | Allows conservative compiler selection. |
| `[[forward_progress_usage(weak)]]` | Schedules for infrequent impediments such as occasional contention. |
| `[[forward_progress_usage(simdgroup_parallel)]]` | Schedules for code that frequently impedes progress across SIMD groups. |
| `MTLForwardProgressUsage` | Compute descriptor policy. An explicit descriptor takes precedence over an explicit shader setting according to the SDK. |
| `[[persistent]]` | Shader declaration of a persistent kernel. |
| `optimizeForPersistentKernel` | macOS/iOS 27 pipeline tuning. The descriptor excludes combining this knob with `.weak`. |
| `recommendedPersistentThreadgroupsPerGrid(forThreadsPerThreadgroup:)` | Pipeline-specific group-count recommendation for the chosen group shape. |
| `#pragma METAL contention_relief` | `default`, `automatic`, or `none` controls eligible functions. The pipeline descriptor supplies the policy for functions using `default`. |
| `MTLContentionRelief` | Compiler strategy across applicable functions. Separately compiled functions preserve their compile-time settings. |
| `coherent(device)` | Enables the device-coherent buffer path where supported. Ordinary device pointers do not by themselves express compatible intergroup coherence. |
| `memory_coherence_device` | Corresponding texture coherence qualifier on applicable texture declarations. |
| `atomic_fetch_add_explicit` | Contended read-modify-write. One per reserved SIMD batch can be far cheaper than one per lane. |
| `memory_order_release`, `memory_order_acquire` | MSL 4.1 publication and observation where supported with the compatible memory flags. |

[MSL 4.1 specification](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf), [Forward-progress modes](https://developer.apple.com/documentation/metal/mtlforwardprogressusage), [Persistent pipeline optimization](https://developer.apple.com/documentation/metal/mtlcomputepipelinedescriptor/optimizeforpersistentkernel), [Contention relief](https://developer.apple.com/documentation/metal/mtl4computepipelinedescriptor/contentionrelief).

A single-producer slot publishes a **generation** after its payload write. A consumer can try the generation and move on if the slot is unavailable. The slot's next producer still needs evidence that every prior reader has retired. An equality check on a recycled counter alone admits an ABA failure when its representation wraps while old work can still observe it. The publication generation, claimed work, and storage reuse interval are separate invariants.

```metal
#include <metal_stdlib>

struct ReadyResult {
    uint value;
    uint available;
};

static inline void publish(
    coherent(device) device uint* values,
    coherent(device) device metal::atomic_uint* epochs,
    uint slot, uint generation, uint value)
{
    values[slot] = value;
    metal::atomic_store_explicit(
        epochs + slot, generation, metal::memory_order_release, metal::mem_flags::mem_device);
}

static inline ReadyResult try_receive(
    coherent(device) const device uint* values,
    coherent(device) device metal::atomic_uint* epochs,
    uint slot, uint generation)
{
    const uint observed = metal::atomic_load_explicit(
        epochs + slot, metal::memory_order_acquire, metal::mem_flags::mem_device);
    return observed == generation ? ReadyResult{values[slot], 1u} : ReadyResult{0u, 0u};
}
```

Initialize each epoch to a different value. Publish at most once per slot and generation. Every consumer that sees the publication can read the coherent data before reuse. `try_receive` deliberately returns when unavailable. Scheduling hints do not make an arbitrary inter-threadgroup dependency graph deadlock-free. A GPU-wide barrier constructed by incrementing a counter and spinning until every logical group arrives can hang if resident waiting groups occupy the resources needed to schedule the remaining arrivals. A separate dispatch, or a bounded algorithm with a specific supported residency and progress contract, changes the execution graph rather than just the qualifier. [MSL memory ordering](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

## Texture, sampling and tile residency

Filtering, texture storage, and render attachments each have a separate type system. A texture has a dimensionality, pixel format, usage, storage mode, mip range, and array shape. A sampler defines coordinates, address extension, filtering, LOD policy, and optionally depth comparison or min/max reduction. A shader stage and function determine which operations are legal. A render attachment adds sample count and load, store, clear, or resolve obligations.

| Mechanism | Consequence |
|---|---|
| `access::sample` | Filtered coordinates with a sampler, with a legal sampling mode for the stage. |
| `access::read`, `access::write`, `access::read_write` | Discrete element access and view/format requirements. A read-write texture is a different type from a filtered sampled texture. |
| `sample(..., level(lod))` | Explicit mip choice. Useful for compute or superseding an unreliable implicit derivative. |
| `gradient2d` | Explicit texture footprint, particularly after coordinate transforms or divergent conditions. Supply derivatives in the transformed coordinate space. |
| `gather` | Samples a neighborhood for a chosen component. Component order and footprint must match the algorithm. |
| `sample_compare` | Compares depth as part of sampling. Filtering comparison outcomes and comparing a filtered depth give different results. |
| `coord::pixel`, `coord::normalized` | Define sampler coordinate units. A texel center is half a pixel from its edge under the applicable sampling convention. |
| `clamp_to_edge`, `clamp_to_zero`, `clamp_to_border` | Different extension rules. Edge, border, and zero produce distinct convolution results. |
| `MTLSamplerDescriptor.lodBias` | Adds a sampler LOD preference on supported hardware. Apple10 is the documented family minimum. |
| Sampler min/max reduction | Selects a footprint extremum, useful for conservative filtering. Apple10 is the documented family minimum. |
| `texture2d_ms` | Per-sample access to multisample storage. A resolved image has a different representation and may average information the consumer needs. |
| `[[color(i)]]` fetch | Reads the current attachment value where supported. Coordinate reach and stage are narrower than a texture sample. |
| `imageblock<T, imageblock_layout::explicit>` | Explicit per-pixel tile-local state. The declared layout and sample count consume the same tile memory budget as other tile state. |
| `imageblock_layout::implicit` | Attachment-derived tile layout. Changing target formats or sample counts changes storage requirements. |
| `[[raster_order_group(N)]]` | Orders applicable accesses to a pixel location. It leaves independent pixels and other scopes free. |
| `MTLStoreActionMultisampleResolve` | Writes the resolved target. Preserve the multisample source as well only when the selected store action promises it. |
| `MTLRasterizationRateMap` | Separates logical screen coordinates from physical raster or attachment coordinates with per-region rates. |
| `MTLTextureViewPool` | Creates lightweight views for supported cases. A different view still refers to the same backed storage. |

[MSL texture, sampler, and imageblock declarations](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf), [Texture format feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6), [Metal 4 texture view pools](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api), [Order-independent transparency with imageblocks](https://developer.apple.com/documentation/Metal/implementing-order-independent-transparency-with-image-blocks).

**Bounded order-independent transparency** uses an explicit imageblock of the nearest N fragments with per-pixel depth ordering. Insert a fragment into its depth-ranked position, evict or approximate the far tail, then compose back-to-front using premultiplied `source + destination * (1 - source.a)`. For depths `0.2, 0.8, 0.4` and two retained layers, the exact slots hold `0.2, 0.4` regardless of arrival order if insertion is ordered correctly. The third contribution is lost with plain eviction. A weighted tail stores a separate approximate integral and bounds memory, but introduces approximation and depends on the weighting law. The useful contract is “nearest two exact plus weighted tail,” with a budget derived from sample count, tile size, and imageblock bytes per sample. Layer ordering is only one source of error. The render target transfer function must also match the blend domain.

An sRGB color texture can decode color through the view format, while an unorm mask preserves its encoded shape value. Encode and blend are separate operations. Blending physically meaningful linear values requires the appropriate representation at the attachment boundary. Premultiplication multiplies RGB by coverage or opacity in that domain. A sample `(0.8, 0, 0, 0.5)` interpreted as premultiplied already carries energy 0.8 red. If it is straight alpha, its premultiplied red is 0.4. Confusing them creates colored fringes after filtering. [MSL pixel formats and texture conversions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf).

## Geometry generation and GPU-driven draws

**Vertex pulling** computes the attribute address in the vertex shader from `[[vertex_id]]` or `[[instance_id]]`. Hardware vertex fetch takes a layout and location from `MTLVertexDescriptor`. Pulling can access packed meshes, interleaved LODs, or arbitrary index encodings, while hardware fetch can supply a convenient conversion and addressing contract. Both feed a clip-space `[[position]]` output. Frag input `[[position]]` is raster-space output, and its `w` semantics differ from original clip-space W. An explicit interpolation qualifier controls whether a varying is perspective-correct, affine, flat, center-sampled, centroid-sampled, or per-sample.

| Term | Pipeline contract |
|---|---|
| `[[flat]]` | Holds a primitive’s chosen provoking value, suitable for integer labels. |
| `[[center_perspective]]` | Perspective interpolation at the pixel center. Default behavior on common supported floating varyings. |
| `[[centroid_perspective]]` | Selects an in-primitive sample position when needed near edges. |
| `[[sample_no_perspective]]` | Evaluates an affine varying at the sample position. Introduces per-sample handling. |
| `[[barycentric_coord]]` | Supplies primitive barycentrics subject to device and interpolation support. |
| `[[primitive_id]]` | Identifies a primitive under pipeline-specific support. A mesh path can transport primitive metadata through an explicit primitive record. |
| `[[object]]` | Object shader runs over candidates and determines how many mesh groups to launch. |
| `object_data` | Address space for the object-to-mesh payload of an object group. |
| `mesh_grid_properties` | Sets the grid of mesh threadgroups dispatched for an object. |
| `[[mesh]]` | Cooperatively emits vertices and primitives. Requires a mesh-capable render pipeline. |
| `mesh<V, P, MaxV, MaxP, topology::triangle>` | Templated output storage with explicit upper bounds on vertices and primitives. |
| `set_vertex`, `set_index`, `set_primitive`, `set_primitive_count` | Populate bounded output records and indices, and publish the primitive count to rasterization. |
| `MTLIndirectCommandBuffer` | Stores commands generated by CPU or GPU. Descriptor controls command types, inheritance and resource slots. |
| Indirect draw arguments | Buffer fields provide draw count or geometry arguments at execution. They carry fewer command choices than an ICB. |
| GPU culling and amplification | Encode surviving meshlets or objects from bounds, LOD and visibility. Keep count generation ordered before command or index consumption. |
| Vertex amplification | Replicates per-view output for applicable hardware and API. Account for view ID, viewport mapping, and layer mapping. |

[MSL mesh type](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=75), [MSL interpolation](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=176), [Metal mesh and indirect feature availability](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=4).

A GPU-driven meshlet renderer can follow **coverage bounds → visible index ranks → command or mesh group generation → mesh expansion → shading**. Build the culling inputs as small bounding records. Keep material and vertex residency independent of whether the CPU performed the draw encoding. For example eight selected meshlets can share a compact visible list and one indirect object dispatch. The object stage can emit zero groups for an occluded candidate, or multiple groups for subdivision. A local decision at object time saves work only after that stage can obtain its bounds. If the cull result already lived in a compute pass, double culling consumes both bandwidth and launch cost.

In an ICB pipeline, producing command records and interpreting those records are distinct resource accesses. Encode the ordering between them, include every indirectly used pipeline and buffer in lifetime and residency planning, and derive valid execution ranges. Otherwise the command stream itself can be in bounds while it names expired geometry. Apple7 starts mesh shading on Apple GPUs. Apple9 starts indirect mesh arguments and ICB mesh draws according to the October feature table. Legacy tessellation support belongs to the Metal 3 programming model in that table. [Metal compute passes and ICBs](https://developer.apple.com/documentation/metal/compute-passes), [Metal feature availability](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=4).

## Traversal and shading continuations

An acceleration structure is a built representation of geometry, instances, motion and primitive metadata. The programmable traversal path and hit shading are independent decisions. **Intersector** performs traversal and returns a typed result. **Intersection query** exposes candidate iteration and explicit commitment. **Intersection functions** handle procedural geometry or custom acceptance at candidate time. **Visible material functions** can be selected after a hit. Moving any-hit work out of opaque geometry can change traversal throughput more than rewriting final lighting.

| Mechanism | Consequence |
|---|---|
| `MTLPrimitiveAccelerationStructureDescriptor` | Defines a primitive-level build from geometry descriptors, such as triangles, bounding boxes, or curves. |
| `MTLInstanceAccelerationStructureDescriptor` | Defines instance references, transforms, masks, flags, and routing offsets. Its referenced structures also need residency. |
| `MTL4IndirectInstanceAccelerationStructureDescriptor` | Address-driven instance inputs support GPU-generated builds on eligible devices. Keep input address ranges live through build execution. |
| Refit, rebuild, compaction | Refit preserves structure topology within the API contract. Rebuild adjusts it. Compaction copies to a smaller allocation after obtaining its size. A long sequence of refits can degrade traversal quality. |
| `ray` | Specifies origin, direction, and interval. Normalizing the direction changes the interpretation of minimum and maximum distance. |
| `intersector<instancing, triangle_data>` | Requests a compatible acceleration-structure type and typed triangle results. Tags influence legal overloads, payload and results. |
| `intersection_query<...>` | Explicit candidate control, useful when a shader needs to choose which candidates to commit. |
| `[[intersection(triangle, triangle_data, instancing)]]` | Declares a triangle tester with triangle and instance data. Match the tagged table and traversal signature. |
| `[[intersection(bounding_box, ...)]]` | A conservative box candidate invokes a procedural test. Accept a geometrically valid distance in the ray interval. |
| `[[accept_intersection]]` | Member for accepting a candidate. A compatible triangle tester can return `bool` directly. |
| `[[distance]]` | Reports a distance for procedural hits. Keep it in the traversal ray’s parameterization. |
| `[[payload]]` and `ray_data` | Traversal-supplied shader payload. Side effects performed during a candidate test can persist even when that candidate is rejected. |
| `intersectionFunctionTableOffset` | Instance and geometry routing offsets select intersection functions according to the tagged traversal and descriptor. |
| `function_id` | MSL 4.1 result field when the tags include `intersection_function_buffer`. The reference result uses `get_function_id()` under the same condition. |
| Per-primitive data | Copies a suitable small record into the acceleration structure. Amortize loads against build size, memory residency, and update frequency. |
| Ray masks and opacity flags | Cull classes of instances and identify where traversal can skip custom acceptance. |
| Any-hit termination | Early termination answers the visibility predicate. A closest-hit material query requires the appropriate nearest intersection behavior. |

[Metal ray-tracing programming model](https://developer.apple.com/documentation/metal/ray-tracing-with-acceleration-structures), [MSL tagged ray-tracing types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=62), [Per-primitive data](https://developer.apple.com/documentation/metal/improving-ray-tracing-data-access-using-per-primitive-data), [Apple ray-tracing implementation guidance](https://developer.apple.com/videos/play/wwdc2023/10128/).

For an alpha-tested foliage hit behind an opaque wall, push the wall’s opaque classification into geometry metadata. An any-hit shadow ray can terminate on the wall without evaluating final material code. Closest-hit camera rays preserve material identity, barycentrics, and a space for their rendering contract. A reusable shading architecture turns that result into a value such as **surface interaction**, with world position, orientation, geometric and shading normals, differentiated UVs or an explicit LOD, and material identity. An implementation can then choose a static callable policy for a restricted material family or a linked visible-function table for dynamic identity. Intersection tests remain focused on geometric acceptance. Use a separate queue of continuations only when compaction or material sorting recovers more coherent shading than it costs in payload traffic, extra passes, and reordering.

MetalFX denoising and reconstruction are temporally stateful consumers of the renderer. Match motion convention and scaling, depth convention, jitter, roughness and normal encoding, exposure, and history reset semantics to the effect descriptor. A camera cut publishes a discontinuity. Feeding valid current-frame radiance with stale history is still a contract violation. The framework capability check and shader language version are separate. [Real-time neural rendering with Metal](https://developer.apple.com/videos/play/wwdc2026/359/).

## Cooperative matrices and tensors

Four incompatible meanings of “matrix” occur in one render or ML pipeline. A native `float4x4` is a per-invocation value. A SIMD-group 8×8 matrix is distributed across one SIMD group. A Metal tensor is a typed view over storage with extent, stride, layout and offset metadata. A cooperative tensor distributes operation fragments across cooperating lanes or groups and can retain intermediates in the representation required by TensorOps. A shared pointer to row-major data gives none of those cooperative contracts by itself.

| Construct | Representation and consequence |
|---|---|
| `simdgroup_float8x8`, `simdgroup_half8x8` | Distributed fragment types from the SIMD-group matrix interface. Use supported operations instead of relying on an undocumented lane-element mapping. |
| `simdgroup_load`, `simdgroup_store` | Convert between matrix memory and fragment representation. Plane orientation, leading dimension, and edges belong to the operation. |
| `simdgroup_multiply_accumulate` | Cooperative matrix multiply into a fragment accumulator. Every participant needs compatible arguments and control flow. |
| `tensor<device T, dextents<int, R>>` | Bound tensor view, with dynamic extents and explicit address space. |
| `tensor_handle`, `tensor_inline` | Descriptor placement parameter. A handle refers to a descriptor and an inline tensor contains its descriptor. Both represent non-owning data views. |
| `extents`, `dextents` | Static or dynamic shape descriptions. Static facts can erase bounds work and select a more direct implementation. |
| `tensor.slice`, `tensor_offset` | Slicing changes origin and potentially static extents. An offset tag represents shifted handle origins. Multi-plane origins and extents must honor scale-block alignment. |
| `mpp::tensor_ops::matmul2d_descriptor` | Captures output tile dimensions and operation mode. `multiply_accumulate` preserves prior contributions and `multiply` overwrites. |
| `execution_simdgroups<N>` | Declares the cooperating execution scope. Choose a compatible pipeline shape. |
| Cooperative TensorOps destination | Can keep a partial output in distributed registers across K blocks and apply an epilogue before storing. Bind and dispatch with the required threadgroup dimensions. |
| `MTLTensorDescriptor` | Declares host tensor representation, including format, dimensions, strides, usage, and auxiliary planes where applicable. |
| `MTLTensorExtents` | Dimensions or strides in innermost-first order. Matrix extents for row-major M×K are `[K, M]`; row stride is measured in elements. |
| `tensor_blockwise` | MSL 4.1 declares block-scaled tensor data with auxiliary scales. Match axes and packing to the operation's supported combinations. |
| `MTLTensorPlaneTypeScales` | 27 SDK auxiliary plane kind. The scale type is `MTLTensorDataTypeMetalFloat8UE8M0` with block factors `[32, 1, ...]` for this descriptor. |
| `MTLTensorBufferAttachments` | Supplies backing allocations and offsets for data and auxiliary planes. Include every plane’s storage in residency and alias identities. |

[MSL tensor types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=84), [Metal Performance Primitives programming guide](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf), [WWDC26 custom Metal tensor operations](https://developer.apple.com/videos/play/wwdc2026/330/), [Metal tensors](https://developer.apple.com/documentation/metal/mtltensor).

### Tiled tensor views

This kernel computes a row-major product through three sliced tensor views. An output threadgroup selects a row band of A, a column band of B, and their output tile in C. The operation owns layout lowering, K accumulation, and cooperative scheduling inside that tile.

```metal
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

[[kernel]] void product_tiles(
    metal::tensor<device float, metal::dextents<int, 2>> a [[buffer(0)]],
    metal::tensor<device float, metal::dextents<int, 2>> b [[buffer(1)]],
    metal::tensor<device float, metal::dextents<int, 2>> c [[buffer(2)]],
    uint2 tile [[threadgroup_position_in_grid]])
{
    constexpr auto descriptor = mpp::tensor_ops::matmul2d_descriptor(16, 32);
    const int2 origin = int2(tile) * int2(descriptor.n, descriptor.m);
    auto lhs = a.slice(0, origin.y);
    auto rhs = b.slice(origin.x, 0);
    auto result = c.slice(origin.x, origin.y);
    mpp::tensor_ops::matmul2d<descriptor, metal::execution_simdgroups<4>>{}.run(lhs, rhs, result);
}
```

For A as M×K and B as K×N the host extents are A `[K, M]`, B `[N, K]`, C `[N, M]`. A row-major buffer view with 40 logical columns but a padded physical row uses shape `[40, rows]` and strides `[1, paddedColumns]`. Output group `(x,y)` begins at C column `x * descriptor.n` and row `y * descriptor.m`. The corresponding slices leave both operands’ K dimension origin at zero. For row `[1, 2, 3]` and column `[4, 5, 6]`, the element is `32`, independent of padding bytes. Bind `MTLTensor.gpuResourceID` in the buffer slot with the compatible Metal 4 argument table method. Use full groups with four SIMD groups and the exact required pipeline setting where applicable. Handle output edges using documented dynamic slice bounds and the selected descriptor’s constraints. [Apple inline Metal ML sample](https://developer.apple.com/documentation/metal/running-inline-ml-operations-in-a-shader-with-metal-4), [MPP GEMM tiling](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=6).

The structural unit of specialization is an **output tile × execution scope × layout × accumulation mode**, rather than a process-global “use acceleration” switch. TensorOps can select accelerated paths, including GPU neural acceleration in M5, where the data type, layout, operation, family and execution scope support it. ANE selection for a model in the ML encoder is a separate mechanism. The supported scope and dtype tables apply per operation. The MSL 4.1 block-scaled operands and auxiliary planes preserve packed data until the supported operator consumes it. An FP8 or FP4 payload whose scales index the wrong logical axis will produce plausible but systematically corrupted values. A transposed view changes which original dimension the innermost block represents. Treat transposition and block scaling as part of the representation. [Apple TensorOps on M5 and A19](https://developer.apple.com/videos/play/tech-talks/111432/), [WWDC26 block-scaling formats](https://developer.apple.com/videos/play/wwdc2026/330/).

A K-split creates multiple partial outputs per tile. The combine can be a second pass, or accumulate locally for each output owner. A separate partial-output pass increases parallelism when M and N leave too few groups to occupy the device, and adds traffic and another FP reduction order. In the register-resident path, bias, clamp, activation, packing, and layout conversion are **epilogue** choices. Fuse only operations whose inputs are available in the correct distributed representation. Materializing C and reloading for a single-use epilogue costs a full output write and read. Holding the cooperative result live through an extensive epilogue can reduce occupancy. **Morton ordering** changes threadgroup-to-tile assignment to improve useful neighborhood reuse across both operand axes. It does not change mathematics or supply a GPU execution order guarantee. [MPP tiling, epilogues and walk order](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=8).

## Fusion through mergeable summaries

**Online softmax** is the state algebra behind a streaming attention kernel. For logits `xᵢ` and values `vᵢ`, summarize a nonempty interval by `m = max(xᵢ)`, `d = Σ exp(xᵢ - m)`, and `n = Σ exp(xᵢ - m) vᵢ`. Merge intervals by selecting the new maximum and reweighting **both** the denominator and the numerator for that new reference point. This makes an associative operation in real arithmetic, with identity representing an empty interval. It permits tiled serial folding, SIMD or threadgroup reduction, and split-KV multi-dispatch combining with the same state type.

```metal
#include <metal_stdlib>

struct AttentionPartial {
    float maximum;
    float denominator;
    float4 numerator;
};

static inline AttentionPartial merge_rows(AttentionPartial a, AttentionPartial b) {
    if (a.denominator == 0.0f || b.denominator == 0.0f) {
        return a.denominator == 0.0f ? b : a;
    }
    const float maximum = metal::max(a.maximum, b.maximum);
    const float sa = metal::exp(a.maximum - maximum);
    const float sb = metal::exp(b.maximum - maximum);
    return {
        maximum,
        metal::fma(sa, a.denominator, sb * b.denominator),
        metal::fma(float4(sa), a.numerator, sb * b.numerator)
    };
}
[[kernel]] void combine_attention_splits(
    const device AttentionPartial* partials [[buffer(0)]],
    device float4* output [[buffer(1)]],
    constant uint& split_count [[buffer(2)]],
    uint row [[thread_position_in_grid]])
{
    const device AttentionPartial* first = partials + size_t(row) * split_count;
    auto result = AttentionPartial{-INFINITY, 0.0f, float4(0.0f)};
    for (uint split = 0; split < split_count; ++split) {
        result = merge_rows(result, first[split]);
    }
    output[row] = result.denominator > 0.0f
        ? result.numerator / result.denominator
        : float4(0.0f);
}
```

Dispatch one thread per output row with a valid interval for all `split_count` summaries. Each summary has finite logits among participating keys, and a denominator of zero for an empty or completely masked split. A uniform policy for all-masked rows gives a well-defined zero result. The app must define exceptional logit behavior separately if infinities or NaNs are valid inputs. With one split `m = ln 2, d = 1, n = (3, 0, 0, 0)` and the other `m = 0, d = 1, n = (9, 0, 0, 0)`, the merged max is `ln 2`. Rescaling the second by `1/2` gives `d = 1.5` and `n = (7.5, 0, 0, 0)`; normalized result is `(5, 0, 0, 0)`. Averaging already normalized split outputs gives `6`. It misses the probability mass associated with each split. FP32 merges across different tree shapes can differ in low bits.

A fused attention kernel can produce the summaries in registers or cooperative tensors. Load Q and a K tile, form tiled scores, apply causal and padding masks, update the per-row max and denominator, and accumulate V weighted by rescaled scores. Eventually write each normalized output. This removes a full Q×K score buffer and repeated memory traffic, at the cost of more live state. A decode path with one query row can prefer several independent KV splits to expose parallel work, while a large prefill can use compute-dense tiles and TensorOps. In the final combine small `split_count` favors a contiguous recurrence. Large split counts can use a SIMD reduction by computing a shared maximum before reducing rescaled denominators and numerators, with explicit empty-state handling.

| Term | Structural decision |
|---|---|
| Log-sum-exp | Return `m + log(d)` when downstream code must normalize or combine results again. Guard the empty state. |
| Associative summary | Design pairwise `merge_rows` once and permit sequential or distributed schedules. State operation order if exact reproducibility matters. |
| Causal tile culling | Elide tiles entirely beyond the allowed query-key region. Tile and lane masking remain distinct at partial intersections. |
| Fused epilogue | Use the resident normalized result to apply its one-use transform before writeback. |
| Split-KV attention | Trade partial-output storage and merge cost for more independent tile work. |
| Head and value dimension specialization | Use distinct static shapes for QK and V where their dimensions differ. A single hardcoded head size blocks asymmetric representations. |
| Layout-preserving views | Pass extents and strides through a view when repacking every dispatch would consume more bandwidth than the actual operation. |
| Prefix and suffix staging | Reuse K and V cache regions with independently evolving extents and a stable logical position model. Causal predicates operate on logical positions. |

[FlashAttention formulation](https://arxiv.org/abs/2205.14135), [MLX shape-driven Metal attention dispatch](https://github.com/ml-explore/mlx/blob/v0.33.0/mlx/backend/metal/scaled_dot_product_attention.cpp), [llama.cpp TensorOps attention kernel](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-metal/kernels/fa_tensor.metal), [Metal Performance Primitives guide](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf).

## Graph lowering and compiler artifacts

Metal offers two independent graph boundaries. A **function stitch graph** becomes one shader function with value edges. A **pass graph** becomes encoded work with resource-lifetime and memory edges. A pure color transform can remain a value and compile in the first graph. An exposure derived from the entire image needs reduction, then a separate consumer dispatch or draw. A lens warp whose output is sampled by multiple dependent effects may become an allocated image. Choosing the boundary determines aliasing, fusion, dispatch cost, and precision loss from intermediate formats.

The field **adapted radiance** below feeds both highlight compression and a saturation-neutral reconstruction. The application assembles a diamond. Inserting an optional highlight node changes the emitted shader function and does not add a per-pixel policy branch.

```metal
#include <metal_stdlib>

[[stitchable]] float3 adapt_radiance(float3 radiance, float3 balance) {
    return radiance * balance;
}

[[stitchable]] float3 compress_highlights(float3 radiance, float shoulder) {
    const float peak = metal::max(radiance.x, metal::max(radiance.y, radiance.z));
    return radiance / (1.0f + shoulder * metal::max(0.0f, peak - 1.0f));
}

[[stitchable]] float3 retain_dark_chroma(float3 original, float3 compressed) {
    const float amount = metal::smoothstep(0.2f, 0.8f, metal::dot(original, float3(0.2126f, 0.7152f, 0.0722f)));
    return metal::mix(original, compressed, amount);
}
```

```swift
import Metal

func toneFunctionLibrary(
    on device: any MTLDevice,
    adapt: any MTLFunction,
    compress: any MTLFunction,
    retainChroma: any MTLFunction
) throws -> any MTLLibrary {
    let radiance = MTLFunctionStitchingInputNode(argumentIndex: 0)
    let balance = MTLFunctionStitchingInputNode(argumentIndex: 1)
    let shoulder = MTLFunctionStitchingInputNode(argumentIndex: 2)
    let adapted = MTLFunctionStitchingFunctionNode(
        name: adapt.name, arguments: [radiance, balance], controlDependencies: [])
    let compressed = MTLFunctionStitchingFunctionNode(
        name: compress.name, arguments: [adapted, shoulder], controlDependencies: [])
    let tone = MTLFunctionStitchingFunctionNode(
        name: retainChroma.name, arguments: [adapted, compressed], controlDependencies: [])
    let graph = MTLFunctionStitchingGraph(
        functionName: "tone", nodes: [adapted, compressed, tone], outputNode: tone, attributes: [])
    let descriptor = MTLStitchedLibraryDescriptor()
    descriptor.functions = [adapt, compress, retainChroma]
    descriptor.functionGraphs = [graph]
    return try device.makeLibrary(stitchedDescriptor: descriptor)
}
```

The graph shares the `adapted` node. Calling through an inlined linked function or appropriate visible-function table uses the generated signature `float3(float3, float3, float)`. Require linear nonnegative input and nonnegative shoulder; the function's operation names describe practical choices within that domain. A variant that drops compression can use the adapted output node and a two-input signature. An ABI-stable material dispatcher can keep a common signature at the entry point and select the appropriate linked body. A host-side typed expression tree can prevent connecting display-encoded output to `adapt_radiance` by distinguishing display and scene-linear values. The SDK’s `MTLFunctionStitchingNode` protocol itself carries no such application-level color type. Include graph topology with function versions in the cache key. Value edges order prerequisite calculations. A side-effect node, for example a resource write, needs explicit control dependencies when value edges do not express its ordering. [Metal function node semantics](https://developer.apple.com/documentation/metal/mtlfunctionstitchingfunctionnode), [Stitched library API](https://developer.apple.com/documentation/metal/mtlstitchedlibrarydescriptor).

A pass compiler can lower logically typed edges into resource uses. For **scene-linear RGBA → luminance tiles → scalar exposure → scene-linear tonemap → presentable image**, a luminance projection is a value transform, while tile summaries and exposure require buffer resources. Retain the full scene-linear allocation through the tonemap read, merge independently computed luminance tiles in a later dispatch, and order `.dispatch` exposure writes before `.fragment` tone reads. Store the presentable image once when the tonemap can write directly to the target. A planner may alias dead luminance scratch with a later independent allocation only after all its consumers complete. This graph has two different scheduling dominators: the statistics producer gates tone mapping, and the last scene-linear texture use gates reuse of its storage.

| Compilation artifact | What its boundary means |
|---|---|
| AIR | Frontend lowers MSL functions and stage metadata to Metal intermediate representation. `-S -emit-llvm` can expose source-level lowering, address-space types, unrolling and surviving calls. |
| `.metallib` | Container for Metal functions linked and loaded by the host. A function can remain unspecialized. |
| `MTL4SpecializedFunctionDescriptor` | Pairs a function descriptor with function constant values for compilation. |
| `MTL4StaticLinkingDescriptor` | Describes link inputs for compatible pipeline creation. |
| `MTL4PipelineStageDynamicLinkingDescriptor` | Describes dynamic callable linkage for a pipeline stage using compatible stage descriptors. |
| `MTL4Archive`, `MTL4CompilerTaskOptions.lookupArchives` | Archive lookup is part of compilation. A compatible archive must cover concrete descriptors and target GPU. |
| `MTL4PipelineDataSetSerializer` | Can harvest the descriptor data for a pipeline script, binaries for an archive, or both, based on configuration. |
| `metal-tt` | Translates a pipeline configuration and linked library IR for an offline target GPU or family as supported. |
| `MTLPixelFormatUnspecialized`, `MTL4BlendStateUnspecialized` | Fields intentionally deferred in a flexible render pipeline. The specialization descriptor only fills deferred fields. Use the original unspecialized state as the source for each variant. |
| `MTL4PipelineOptions.shaderReflection` | Reflects aspects of the resulting pipeline. Binding index plus reported member offsets, alignment, and total size distinguish layouts that share a reflected type tag. |

[Metal 4 compiler workflow](https://developer.apple.com/documentation/metal/using-the-metal-4-compilation-api), [Shader libraries and AIR](https://developer.apple.com/documentation/metal/metal-libraries), [Pipeline serialization](https://developer.apple.com/documentation/metal/mtl4pipelinedatasetserializer), [Render pipeline specialization restrictions](https://developer.apple.com/documentation/metal/mtl4compiler/newrenderpipelinestatebyspecializationwithdescriptor%3Apipeline%3Acompletionhandler%3A).

### Metal Shader Converter 4.0 beta

`metal-shaderconverter` and `libmetalirconverter` translate DXIL to Metal library artifacts for an eligible Metal runtime. The converter’s 4.0 beta adds two-dimensional compute derivatives and enables NaN/Inf optimization by default. Its 3.1 line added the converter library on iOS. The converter’s 3 line added function constants, framebuffer fetch, and intersection function buffers. Those numbers version the converter, separately from the MSL revision and the host API. A converted shader inherits an argument-buffer and source-ABI translation contract, including Tier 2 argument-buffer support on the documented baseline of macOS 14 or iOS 17 for the full supported feature set. A DXIL source with NaN sentinels or compute derivative assumptions must match the converter version and shader assumptions when migrating its PSO cache. [Apple Metal Shader Converter downloads and version history](https://developer.apple.com/metal/shader-converter/).

## Numerical lowering and throughput

Contraction, reassociation, transcendental approximation, conversion rounding, and storage conversion are independent controls. An authored operation containing `fma` expresses one fused rounding. A sum written across three statements can still be algebraically transformed under applicable math mode. Metal's safe arithmetic mode still permits contraction within expressions unless disabled where separate roundings matter. An explicitly chosen precise transcendental can coexist with relaxed ordinary arithmetic.

| Control or mechanism | Material distinction |
|---|---|
| `-fmetal-math-mode=fast` | Allows optimizations that assume absence of infinities and NaNs. A NaN sentinel contract is incompatible with that assumption. |
| `-fmetal-math-mode=relaxed` | Preserves NaN and infinity behavior where specified while allowing other transformations. Compensated summation still needs a tighter arithmetic contract. |
| `-fmetal-math-mode=safe` | Disallows unsafe reassociation. Pair with an explicit contraction policy where the algorithm requires two independently rounded operations. |
| `-fmetal-math-fp32-functions=precise` | Chooses precise FP32 math functions independently of expression math mode. |
| `#pragma METAL fp math_mode(safe)` | Scope-local arithmetic policy. A separately compiled helper retains its own settings. |
| `#pragma METAL fp contract(off)` | Forbids permitted implicit contraction within the scope. Explicit `fma` remains intentional. |
| `metal::fast::`, `metal::precise::` | Select an available per-call math contract. Domain assumptions and documented errors vary with the builtin. |
| `-fmetal-rtz-fp-conversion` | MSL 4.1 default toward-zero policy for supported narrowing FP conversions. The host equivalent is `MTLCompileOptions.floatingPointConversionRoundingMode`. |
| `as_type<T>` | Bit reinterpretation with compatible representation, separate from numeric conversion. |
| `interleave(ushort2) → uint`, `deinterleave(uint) → ushort2` | MSL 4.1 even/odd bit interleaving for uses such as Morton tile order. Corresponding overloads accept 8- and 32-bit components. |
| `-ftexture-write-rounding-mode=native\|rte\|rtz` | Separate texture-write conversion policy. Match supported pixel type and GPU family. |
| `-fpreserve-invariance`, `[[invariant]]` | Vertex invariance for consistent output computations across compatible pipelines. Compiler restrictions on transforms can change cost. |
| `-fmax-total-threads-per-threadgroup=` | Translation-unit group maximum. The corresponding shader attribute takes precedence and can constrain separately compiled pipeline linkage. |
| `metal_fp4_e2m1_format`, `metal_fp8_e4m3_format`, `metal_fp8_e5m2_format` | Format types for supported packed operations. Exponent range, precision and exceptional value encodings differ. |
| `metal_fp8_ue8m0_format` | Unsigned exponent-only block scale representation. A scale is part of the tensor's representation. |
| `int2b_format`, `uint2b_format` | Packed two-bit element formats with legal packing widths. Compute operates through the supported unpacking and typed operations. |
| FP32 accumulation with narrow inputs | Decouples transfer size from sum precision. The output may still narrow only at a store or conversion. |
| Compensated merge | Preserves a residual with a specified rounding order. It can fail if an algebraic optimizer erases the rounding that creates it. |

[MSL compiler math policy, 4.1 packed types and conversions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf), [Metal compiler options](https://developer.apple.com/documentation/metal/mtlcompileoptions).

For finite reference inputs and the relevant rounding and underflow assumptions, TwoSum returns a rounded sum and its error. Given FP32 `a = 16,777,216` and `b = 1`, the nearest-even sum is `16,777,216` and the residual is `1`. The residual disappears if the compiler rewrites differences as exact algebra. It also cannot recover values already lost during a prior data conversion.

```metal
#include <metal_stdlib>

struct CompensatedSum {
    float rounded;
    float residual;
};

static inline CompensatedSum two_sum(float a, float b) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float rounded = a + b;
    const float b_rounded = rounded - a;
    return {rounded, (a - (rounded - b_rounded)) + (b - b_rounded)};
}
```

A compute workload’s critical path can move from bandwidth to instruction throughput, scoreboard stall, low active-lane utilization, register pressure, or threadgroup capacity after fusion. A theoretical output size estimates memory traffic only once the access pattern, cache reuse, and eliminated intermediates are known. One 4K image in RGBA16Float is about 63.3 MiB. Avoiding an extra store and reload eliminates about 126.6 MiB of logical traffic even with unchanged arithmetic. Data-resident reuse can keep some of that traffic out of device memory. Report measured bytes separately.

| Evidence | Question it resolves |
|---|---|
| Shader AIR or GPU binary translation | Did the static policy inline, specialize, or leave indirect work? Code generation establishes shape and does not by itself establish latency. |
| Register usage and spills | Does an extra accumulator or unrolled stencil reduce simultaneous live SIMD groups or spill private state? |
| Occupancy and limiter counters | Which resource limits resident work, and which operation is currently throughput-limited? |
| GPU capture dependencies | Did a coarse barrier or serialization eliminate overlap between otherwise independent stages? |
| `MTL4CounterHeap` timestamps | Samples named GPU points. Use compatible devices, stages, granularity, and resolve paths. |
| `gpucapture`, `gpudebug` | macOS 27 command-line capture and analysis tools. A recorded capture provides command and resource evidence distinct from end-to-end throughput. |
| Warm, cold and steady-state intervals | Separate compile/cache cost, CPU submission overhead, and GPU execution. A tiny workload can be launch-bound. |

[Metal debugger](https://developer.apple.com/documentation/xcode/metal-debugger), [Apple occupancy and ray-tracing counters](https://developer.apple.com/videos/play/tech-talks/111374/), [Metal 4 counter heaps](https://developer.apple.com/documentation/metal/mtl4counterheap), [macOS 27 command-line tools](https://developer.apple.com/videos/play/wwdc2026/357/?time=617).

## Model execution boundaries

**Metal Performance Primitives** provides in-shader lowering for fused tensor work. **Metal Performance Shaders** provides device kernels such as `MPSMatrixMultiplication`, whose operation is `C = α op(A) op(B) + β C` and whose matrix descriptors own row byte strides. **MPSGraph** plans an operator graph. **Metal 4 machine-learning encoding** schedules a compiled model in a command buffer alongside draw, dispatch, and blit work. Their graph boundaries determine which producer values can stay live in one shader, which cross an allocation, and which can be consumed by a different engine. [Metal Performance Primitives](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf), [MPS matrix multiplication](https://developer.apple.com/documentation/metalperformanceshaders/mpsmatrixmultiplication), [Metal machine-learning passes](https://developer.apple.com/documentation/metal/machine-learning-passes).

| Boundary object | Required correspondence |
|---|---|
| `metal-package-builder` | Converts a Core ML model to a Metal ML package. Xcode's workflow compiles the package to a Metal-loadable library. |
| `MTL4LibraryFunctionDescriptor` | Identifies the compiled network function. Its model export name and library are pipeline inputs. |
| `MTL4MachineLearningPipelineDescriptor` | Selects the function and concrete input dimensions for specialization where the model is dynamic. Cache by model identity and concrete shape. |
| `MTLTensorBinding` | Reflects the model’s tensor input and output metadata and binding index. Build compatible tensors from reflected shapes, data types, and layouts. |
| `MTLTensorUsageMachineLearning` | Declares suitability for model encoding. The current feature table specifies stride index 0 of one element and at least 64-byte alignment for index 1 for ML encoder use. |
| `intermediatesHeapSize` | Specifies the scratch heap requirement for the pipeline. Its lease follows the encoded network submission. |
| `dispatchNetwork(intermediatesHeap:)` | Queues model execution at `MTLStageMachineLearning`. A GPU dependency orders its consumers. The system selects the model's execution engine. |

[Apple ML model encoding sample](https://developer.apple.com/documentation/Metal/running-a-machine-learning-model-on-the-gpu-timeline), [Machine learning encoder API](https://developer.apple.com/documentation/metal/mtl4machinelearningcommandencoder), [Metal tensor feature limits](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=7).

A neural tone mapper can project a render texture into a model tensor with an explicit exposure convention and channel layout, encode the model with the GPU graph, then reconstruct a render-target image from its output. The extent, stride, physical color units, and history all cross representations. A pass compiler should version recurrent state as an input and output distinct from the temporary heap. Reusing the heap after completion releases scratch, while reusing recurrent state before its reader retires can silently mix frames. The pass dependency is **render fragment → conversion dispatch → machine learning → composite fragment**, with regions and compatible visibility determined for each edge. The corresponding inline TensorOps version is attractive when the model consists of a small supported operation whose inputs and output can remain in the same cooperative kernel. [Apple real-time neural rendering](https://developer.apple.com/videos/play/wwdc2026/359/).
