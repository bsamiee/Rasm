# Metal

## Language, runtime, and device contracts

As of December 19, 2026, Xcode 27.3 build `27C47` is a public release. MSL 4.1 targets the Apple silicon OS 27 generation with `-std=metal4.1` or `MTLCompileOptions.languageVersion = .version4_1`. `__METAL_VERSION__` is `410` in that mode. The macOS 27.4 beta is a separate OS release. Metal Shader Converter 4.0 is a separate tool in beta. [Xcode 27.3 release](https://developer.apple.com/news/releases/release-20261214h), [macOS 27.4 beta](https://developer.apple.com/news/releases/release-20261215d), [MSL version options](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=21), [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/).

Choose the language mode, deployment target, command model, hardware feature, and pipeline geometry separately. MSL 4.1 generic pointers and ordered atomics require Apple7 or later and can be used through either the Metal 3 or Metal 4 command model. `supportsFamily(.metal4)` queries the Metal 4 model. The October 2026 feature tables give these Apple-family boundaries. [Feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=2), [Detecting GPU features](https://developer.apple.com/documentation/metal/detecting-gpu-features-and-metal-software-versions).

| First Apple family | Consequence for a compiled pipeline |
|---|---|
| Apple6 | SIMD vote and permutation operations precede the SIMD reduction and matrix facilities |
| Apple7 | SIMD reductions, scans and matrix operations, mesh shading, Metal 4 argument tables and tensors |
| Apple8 | SIMD shift-and-fill, placement-backed sparse depth/stencil across the family, and some macOS 64-bit atomic min/max operations |
| Apple9 | Full listed 64-bit atomics, indirect acceleration-structure builds, indirect mesh arguments and mesh ICB commands |
| Apple10 | Sampler LOD bias and min/max reduction, universal texture compression and GPU neural acceleration for supported TensorOps combinations |
| Apple11 | M6, compute shader forward-progress guarantees, FP32 denormals and NaN/Inf-preserving vertex interpolation. New RGB formats are limited to texture buffers without shader-write usage |

Read `threadExecutionWidth`, `maxTotalThreadsPerThreadgroup`, `requiredThreadsPerThreadgroup`, and `staticThreadgroupMemoryLength` from the applicable pipeline or descriptor when deriving a launch. Query fine-grained properties including `supportsBCTextureCompression`, `supports32BitFloatFiltering`, and `supportsPlacementSparse` where the tables make support device-specific. [GPU feature tables and footnotes](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6), [Compute grid sizes](https://developer.apple.com/documentation/metal/calculating-threadgroup-and-grid-sizes).

## Address spaces, object lifetime, and entry-point ABI

A pointer or reference includes its pointee's address space. `const device T*` is a read-only path to buffer storage. `constant T&` names the distinct read-only address space used for constant data. Stage pointers still declare a specific address space. MSL 4.1 helper parameters `T*` and `T&` can refer to `thread`, `threadgroup`, or `device`. `constant`, `threadgroup_imageblock`, `object_data`, and `ray_data` remain explicit. An unqualified member function's `this` also changes from `thread` in MSL 4.0 to generic in 4.1. The trailing `thread` in `float evaluate() const thread` preserves the original constraint. `-Wmetal-addr-spaces` under `-std=metal4.0` finds declarations affected by the change. When the compiler cannot prove the space, such as through dynamic linkage, resolving it can introduce a runtime branch. [Apple generic pointer migration and performance](https://developer.apple.com/documentation/metal/writing-reusable-gpu-functions-with-generic-pointers), [MSL address spaces](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=118).

A concrete pointer implicitly widens to a generic pointer. A narrowing `static_cast<device T*>(p)` requires a device-space provenance witness from the caller. `addrspace_cast<device T*>(p)` returns null on a mismatch. Placement `new (storage) device Record{...}` starts an object's lifetime in caller-provided aligned storage. The placement overloads in `<metal_common>` cover `thread`, `threadgroup`, and `device`. Construction grants no synchronization or ownership of the allocation. To construct one object in shared scratch, designate the constructing invocation and publish to the other participants at a suitable barrier. General allocating `new` and `delete`, RTTI, inheritance, virtual dispatch, and exceptions remain outside the restricted C++17 grammar. [Generic pointer casts](https://developer.apple.com/documentation/metal/writing-reusable-gpu-functions-with-generic-pointers), [MSL placement new](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=200), [MSL language restrictions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=13).

A merge operation that reads two generic `const Partial*` pointers can accept local values, shared scratch, or device partials in any combination. If the merge only consumes the record's fields, return the merged value to the caller and let the schedule choose where to store it. A function that issues a device-only atomic must instead take a `device` pointer or recover one under a concrete provenance constraint. Loading a record by value also lets the implementation call a `const thread` member on the local copy.

Separate `device` buffer arguments to a qualified graphics or compute function must designate disjoint ranges. For an in-place algorithm, derive all views from one bound argument and order conflicting accesses in the algorithm. MSL 3.1 global bindings and the Apple silicon 3.2 extension to dynamic libraries and separately compiled functions have different aliasing rules and explicit binding locations. Use fixed-width fields at the host boundary. `size_t` and `ptrdiff_t` belong in internal index calculations, since the stage ABI excludes them from arguments and their records. `metal::uniform<T>` from `<metal_uniform>` promises draw- or dispatch-wide agreement for an eligible value. SIMD-group uniformity is insufficient for that promise. [MSL stage arguments](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=134), [Global bindings](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=194), [Uniform types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=57).

`[[buffer(N)]]`, `[[texture(N)]]`, and `[[sampler(N)]]` select independent slot namespaces. Argument-buffer member `[[id(N)]]` selects a member binding. `[[threadgroup(N)]]` selects host-sized threadgroup scratch. Vertex `[[attribute(N)]]` consumes vertex-descriptor decoding through `[[stage_in]]`. A pointer load follows MSL layout directly. `[[position]]` is clip-space at vertex output and raster-space at fragment input. `[[color(N)]]`, `[[depth(any)]]`, `[[early_fragment_tests]]`, and `[[invariant]]` participate in stage-specific rules. Early fragment tests exclude a shader-produced depth or stencil result. [Stage arguments and attributes](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=135), [Fragment execution and invariance](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=126).

## Qualified templates, captures, and resource specialization

MSL 2.2 introduced qualified templates for stages including `vertex`, `fragment`, `kernel`, and `visible`. `template [[host_name("export")]] kernel void f<T, N>(…);` explicitly instantiates the existing implementation and emits its export. `template <>` supplies an explicit specialization. Use distinct `host_name` strings for distinct instantiations. A qualified function template without an explicit instantiation supplies no host entry point. MSL 4 `[[user_annotation("…")]]` supplies reflection metadata through `MTLFunction.userAnnotation`. An instantiation inherits the annotation unless it declares its own. [Qualified templates and host names](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=132), [Function annotations](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=133).

A separable binomial stencil has three independent choices. The pipeline chooses the stored component type and axis. The tap pack describes the finite support in source order. The reader implements addressing and returns a working FP32 value. The helper can consume other readers without incorporating texture semantics, bindings, or edge behavior into its arithmetic.

```metal
#include <metal_stdlib>

template <int Tap>
static inline float tap_weight() {
    return Tap == 0 ? 6.0f : Tap == -1 || Tap == 1 ? 4.0f : 1.0f;
}

template <typename Read, int... Tap>
static inline float4 binomial(Read read, metal::integer_sequence<int, Tap...>) {
    return ((... + (tap_weight<Tap>() * read(Tap))) * (1.0f / 16.0f));
}

template <typename Component, typename Pixel, bool AlongX>
[[kernel, user_annotation("binomial")]] void blur(
    metal::texture2d<Component, metal::access::read> source [[texture(0)]],
    metal::texture2d<Component, metal::access::write> destination [[texture(1)]],
    uint2 id [[thread_position_in_grid]])
{
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    constexpr int2 axis = AlongX ? int2(1, 0) : int2(0, 1);
    const auto read = [&](int tap) -> float4 {
        return float4(source.read(edge, int2(id), axis * tap));
    };
    destination.write(Pixel(binomial(read, metal::integer_sequence<int, -2, -1, 0, 1, 2>{})), id);
}

template [[host_name("blur_x_half")]] kernel void blur<half, half4, true>(
    metal::texture2d<half, metal::access::read>,
    metal::texture2d<half, metal::access::write>, uint2);
template [[host_name("blur_y_float")]] kernel void blur<float, float4, false>(
    metal::texture2d<float, metal::access::read>,
    metal::texture2d<float, metal::access::write>, uint2);
```

The dispatch covers the destination exactly and supplies equal source and destination extents, disjoint storage, compatible formats, and coordinates within the signed range. `read(edge, int2, int2, uint)` is an MSL 4.1 discrete read with sampler addressing, an integer offset, and an optional mip level. For earlier language modes, a reader can clamp the coordinate explicitly and use `read(uint2)`. `block_read<2, 1>` and `block_read<1, 2>` load supported adjacent texels into `block_color` on eligible views. Sparse variants carry residency information. [Integer-coordinate and block reads](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=251), [Block dimensions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=243).

| Form | Representation and evaluation |
|---|---|
| `[&](int tap) -> float4 { … }` | Default reference capture. The named borrow remains valid through the synchronous call in `blur`. Returning a closure that borrows locals from a completed factory leaves those captures dangling |
| `[read, center](auto i) { … }` | Value captures and generic call operator. Returning it from a centering factory preserves captures by value. A copied handle preserves the original resource identity and depends on its lifetime |
| `[storage = source](uint i) { return float(storage[i]); }` | Init-capture stores the device pointer value in the closure. Pointer and pointee have independent lifetimes |
| `[=, &scratch](uint i) { … }` | Default by-value capture with an explicit reference capture of `scratch`. Copying the closure preserves the borrow |
| `const auto [sum, squared] = moments;` | C++17 structured binding projects the fields of an aggregate result. Sum and second moment can be carried as one reduction value and normalized with the count afterwards |
| `(... + e)` and `(e + ...)` | Unary left and right folds generate different association trees. `(float4(0) + ... + e)` makes the empty-pack identity explicit. Math mode still governs whether grouping survives lowering |
| `if constexpr (p)` | Discards the unselected dependent branch for the concrete template arguments. It can choose an implementation that changes types or static temporary shape |
| `test ? load() : fallback` | Evaluates just the selected operand per lane. `metal::select(a, b, mask)` selects already evaluated operands, and `metal::mix` interpolates by a numerical weight |

Lambdas are available from MSL 3.2. A closure argument gives the compiler a concrete callable to inline. Increasing the pack length increases expansion and can increase register pressure. A dynamic support can reuse the reader in a bounded loop. A fixed tree for a floating-point fold requires a compatible math contract. A divergent range predicate can serialize paths for different active lanes even though it prevents the invalid load for each individual lane. [MSL grammar](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12), [Common selection functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=200).

A two-pass separable support of width `K` uses `2K` tap evaluations per output and transfers an intermediate image. The per-axis FP16 pipeline also rounds the intermediate. A cooperative tile can keep the horizontal results in FP32 scratch and reuse them vertically. For output tile `W × H` and radius `R`, a fused implementation needs a source footprint of `(W + 2R) × (H + 2R)` and a horizontal intermediate of `W × (H + 2R)` before reuse or rolling storage. Its barriers and scratch compete with register and threadgroup residency. A direct two-dimensional kernel can win for short supports if texture cache reuse offsets the extra arithmetic. Derive the schedules from the same separable operator and choose intermediate precision deliberately.

### Specialization and call boundaries

| Decision point | Mechanism and constraint |
|---|---|
| Source instantiation | Template types and non-type parameters determine representation, tile shape, and generated expressions |
| Function specialization | `constant bool detail_on [[function_constant(0)]]` specializes a compiled declaration. `[[texture(1), function_constant(detail_on)]]` makes the slot conditional for the variant |
| Static linkage | Linked private functions or a stitch graph fix the composition when building a library or pipeline |
| Dynamic linkage | A Metal dynamic library supplies eligible code and linkage metadata. A pipeline-linked `visible_function_table<Signature>` enables indexed selection at execution |
| Command encoding | Uniform records, argument-table contents, sampler state, and legal dispatch dimensions select per-operation data |
| Invocation | A lane-varying tag, predicate, or function ID selects an operation from runtime information |

`MTLFunctionConstantValues` supplies a value with the declared type and index to library function creation. The host can lower one material variant into both the specialization constants and its required bindings. A variant enabling detail sampling binds its detail texture. A variant omitting it can leave that slot absent. Function constants can remove code and supported interface entries after front-end type formation. Cache the resulting pipeline by concrete stage functions and constants, linked code, render and vertex descriptors, sample count, and device scope. [Apple function specialization sample](https://developer.apple.com/documentation/metal/using-function-specialization-to-build-pipeline-variants), [MSL function constants](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=164).

`[[stitchable]]` implies `[[visible]]` and adds stitching metadata. An `MTLFunctionStitchingGraph` composes calls with input nodes, value edges, and explicit control dependencies. A scene-linear adaptation can feed both a highlight compression node and a reconstruction node. Share the adaptation node in the graph and keep the host's scene-linear and display-encoded values distinct before lowering them to identical shader vector types. Signature matching is structural and cannot express that color-space invariant. For runtime material selection, obtain function handles from the linked pipeline, populate a signature-compatible visible function table, and retain the reachable functions and resources for its use. Grouping coherent materials can trade indirect, divergent calls for fewer specialized draws. `intersection_function_table` has a separate traversal ABI. [MSL visible and stitchable functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=128), [Function stitching graph](https://developer.apple.com/documentation/metal/mtlfunctionstitchinggraph), [Visible function tables](https://developer.apple.com/documentation/metal/mtlvisiblefunctiontable), [SwiftUI shader effects](https://developer.apple.com/documentation/swiftui/view-graphics-and-rendering).

## Storage layout, residency, and pass lowering

Use access patterns to choose representation. A culling pass can stream an array of `float4` bounding spheres from a structure of arrays and leave material and transform storage untouched. A hit-group consumer can gather the retained fields by compacted index. AoSoA gives groups of lanes dense fields for tiled work while retaining entity blocks. Coalescing, cache lines, alignment, and reuse determine the realized traffic. Compute the bytes for each hot access before changing the whole scene layout. [Apple shader performance guidance](https://developer.apple.com/videos/play/tech-talks/111373/).

| Representation | ABI consequence |
|---|---|
| `float3` and `packed_float3` | `float3` has size and alignment 16. Packed form has size 12 and alignment 4. Convert packed storage to working vectors on load |
| `float3x3` | Three aligned columns occupy 48 bytes. A packed row-major matrix needs explicit interpretation or conversion |
| Shared record | Match field offsets, widths, alignment and array stride. An imported C declaration avoids native Swift tail-padding reuse. A texture handle and its pixel representation have separate ABIs |
| Vertex descriptor | Describes fetch format, offset, stride and step rate. The decoded shader varying can have greater width or alignment than the stored attribute |
| Argument buffer | MSL record with resource references, populated using `MTLArgumentEncoder` or the supported Tier 2 GPU-address and resource-ID encoding. Independently make the referenced allocations available |
| `MTL4ArgumentTable` | Holds addresses and resource IDs at host-indexed slots. A slot can address an argument-buffer record. Encoding snapshots entries while resource bytes remain live |

[MSL size and alignment](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=24), [Argument buffers](https://developer.apple.com/documentation/metal/improving-cpu-performance-by-using-argument-buffers), [Metal 4 argument tables](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api).

Bind an address, keep its backing allocation resident, retain its owner, and order access to its contents. Each operation has a different lifetime. `MTLResidencySet.commit()` publishes membership for a queue or command-buffer residency set. Include indirect resources and heap allocations, and hold staging slices and transients until dependent work completes. Commit feedback can retire a submission's `MTL4CommandAllocator` storage and keep it separate from a reusable `MTL4CommandBuffer`. Cancellation of a CPU consumer leaves recorded or submitted GPU accesses in effect. Drawables follow the presentation lifecycle. [Metal 4 recording and residency](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api), [Residency sets](https://developer.apple.com/documentation/metal/simplifying-gpu-resource-management-with-residency-sets).

A pass planner identifies a use by root allocation, touched bytes or texture subresources, stage, and access mode. Two views of a mip or two buffer slices in the same placement heap can overlap despite different handles. Read–read overlap is independent. Read-after-write, write-after-read, and write-after-write edges require suitable ordering. Track the last physical reader before assigning an aliasing allocation. Memoryless attachments can stay in tile memory for a supported render pass, with a stored or resolved target for external consumers. Private resources can use staging transfers. CPU-visible shared ranges still need ordered reuse. Managed resources, where supported, need the prescribed CPU modification and GPU synchronization operations. [Resource fundamentals](https://developer.apple.com/documentation/metal/resource-fundamentals), [Storage modes](https://developer.apple.com/documentation/metal/choosing-a-resource-storage-mode-for-apple-gpus), [Resource synchronization](https://developer.apple.com/documentation/metal/resource-synchronization).

| Producer → consumer | Mechanism |
|---|---|
| Lanes within one SIMD group | Shuffle or broadcast exchanges registers. `simdgroup_barrier` orders the selected shared memory for the group |
| Threads within one threadgroup | `threadgroup_barrier` with appropriate `mem_flags`. MSL 4.1 adds memory order and memory thread scope without expanding the set of executing participants |
| Dispatch → dispatch in one Metal 4 compute pass | `encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)` between encoded dispatches |
| Pass → pass in one Metal 4 queue | Fence update and wait for a specific dependency, or producer/consumer queue barrier with stage and visibility scope |
| Queue → queue | `MTLEvent` for eligible same-device work. `MTLSharedEvent` also supports supported CPU, cross-device and process synchronization |
| Attachment → later fragment | Use current-pixel or tile-local operations within their scope. A consumer requiring completion of the entire prior fragment stage needs a separate render pass and the dependency across it |

Metal 4 queues require application-managed hazards. A queue's submission order still permits overlap. For automatic exposure, radiance-to-luminance is a value transform inside the tile reduction. Tile summaries and the merged exposure have physical buffer edges. Retain the radiance allocation through tone mapping, order the exposure-producing dispatch before its fragment consumer, and use separate aliases only after all observers retire. A stitch graph can compose the local tone operation inside that fragment stage. [Synchronization within a pass](https://developer.apple.com/documentation/metal/synchronizing-stages-within-a-pass), [Producer barriers](https://developer.apple.com/documentation/metal/synchronizing-passes-with-producer-barriers), [Fences](https://developer.apple.com/documentation/metal/synchronizing-passes-with-a-fence), [MSL shader barriers](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=215).

## SIMD participation, stable scatter, and ordered reductions

`dispatchThreads` gives an exact grid and can create partial edge threadgroups. `dispatchThreadgroups` supplies uniform groups and permits identity padding when cooperation needs a full shape. `[[threads_per_threadgroup]]` and `[[simdgroups_per_threadgroup]]` report actual group geometry. Their `dispatch_` forms report nominal geometry for fixed per-group output strides. Indexing group summaries with each group's actual count can cause a partial group's writes to overlap earlier ones. `[[threads_per_simdgroup]]` reports width, while `metal::simd_sum(1u)` counts current participants. `[[thread_execution_width]]` is the deprecated MSL attribute. [MSL compute execution and geometry](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=157).

`simd_is_first()` elects the first active lane. `simd_ballot` preserves absolute lane positions and `simd_prefix_exclusive_sum(uint(predicate))` assigns a dense rank. `simd_shuffle` requires a valid participating source lane, including in XOR butterfly trees. A quad shuffle or broadcast exchanges a narrower set suitable for compatible derivative work. A collective in a divergent branch communicates among its active invocations. Place a collective before the divergent branch when it must summarize the whole group. Every live invocation in a threadgroup must participate in the same dynamic threadgroup barriers. On Apple silicon a thread that ends stops blocking the barrier, yet early exits still lose any loads or contributions owed to the remaining threads. [MSL barrier participation](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=216), [SIMD and quad collectives](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=217).

Stable compaction decomposes a destination into the sum of three exclusive ranks. The lane ranks within its SIMD group, the SIMD group ranks within its threadgroup, and the threadgroup ranks within the grid. The following first pass computes the first two and exports threadgroup populations. Pad uniformly with zero contributions, use a one-dimensional shape, and choose a group size whose number of SIMD groups is at most its SIMD width. The host binds one `uint` per SIMD group to dynamic scratch with its byte count rounded up to a 16-byte multiple.

```metal
#include <metal_stdlib>

struct Bounds {
    packed_float3 center;
    float radius;
};

[[kernel]] void rank_visible(
    const device Bounds* bounds [[buffer(0)]],
    device uint* ranks [[buffer(1)]],
    device uint* populations [[buffer(2)]],
    constant float4& plane [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    threadgroup uint* offsets [[threadgroup(0)]],
    uint at [[thread_position_in_grid]],
    uint tile [[threadgroup_position_in_grid]],
    uint subgroup [[simdgroup_index_in_threadgroup]],
    uint subgroups [[simdgroups_per_threadgroup]],
    uint lane [[thread_index_in_simdgroup]])
{
    const auto visible = [&](uint i) {
        const Bounds sphere = bounds[i];
        return metal::dot(plane.xyz, float3(sphere.center)) + plane.w >= -sphere.radius;
    };
    const uint keep = at < count ? uint(visible(at)) : 0u;
    const uint rank = metal::simd_prefix_exclusive_sum(keep);
    const uint population = metal::simd_sum(keep);
    if (metal::simd_is_first()) {
        offsets[subgroup] = population;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (subgroup == 0) {
        const uint items = lane < subgroups ? offsets[lane] : 0u;
        const uint base = metal::simd_prefix_exclusive_sum(items);
        const uint total = metal::simd_sum(items);
        if (lane < subgroups) {
            offsets[lane] = base;
        }
        if (lane == 0) {
            populations[tile] = total;
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (at < count) {
        ranks[at] = keep ? offsets[subgroup] + rank : 0xffffffffu;
    }
}
```

The plane has a unit normal and bounds have nonnegative radii. Use distinct argument ranges and a count whose valid ranks fit below the sentinel. Exclusive-scan `populations` in source order and add the appropriate scanned base in a later scatter with the same tile partition. Recursively scan large summary arrays and propagate higher-level bases back down. Scatter source indices when the consumer only needs indirection. For a stable radix pass, assign a rank among lanes with the same digit, scan per-digit tile counts, then add a digit base from the total histogram. A single per-SIMD `atomic_fetch_add_explicit` followed by `simd_broadcast_first` can reserve space with much less global work when scheduling-dependent cross-group order is acceptable. [MSL SIMD examples](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=223), [Dynamic threadgroup memory](https://developer.apple.com/documentation/metal/mtlcomputecommandencoder/setthreadgroupmemorylength%28_%3Aindex%3A%29).

## Persistent kernels and memory publication

A grid-stride loop covers a static partition. A persistent grid claims irregular work from a shared source, amortizes scheduling across short tasks, and must represent queue exhaustion, outstanding producers, and reclamation. `[[forward_progress_usage(automatic)]]`, `weak`, and `simdgroup_parallel` select scheduling assumptions about impeded progress. An explicit `MTLForwardProgressUsage` on the pipeline descriptor takes precedence over an explicit shader choice. The Xcode 27.3 compiler accepts `[[kernel, persistent]]` on a persistent kernel. With OS 27 pipeline tuning, `optimizeForPersistentKernel` and `recommendedPersistentThreadgroupsPerGrid(forThreadsPerThreadgroup:)` tie the resident grid to the compiled pipeline and launch shape. `.weak` is incompatible with persistent optimization. `#pragma METAL contention_relief` uses `default`, `automatic`, or `none`. The pipeline supplies the default, and separately compiled functions retain their own setting. Treat Apple11 compute forward-progress guarantees in the feature tables as a separate device contract. A grid-wide spin rendezvous needs an independently established progress contract for every participant. [Forward-progress modes](https://developer.apple.com/documentation/metal/mtlforwardprogressusage), [Persistent kernel optimization](https://developer.apple.com/documentation/metal/mtlcomputepipelinedescriptor/optimizeforpersistentkernel), [Contention relief](https://developer.apple.com/documentation/metal/mtl4computepipelinedescriptor/contentionrelief), [Forward-progress device availability](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6).

Reservation claims a slot, publication makes its initialized payload visible, and retirement makes the slot reusable. A relaxed atomic increment suffices for a unique reservation. Ordered publication in MSL 4.1 writes the coherent data before a release store. A consumer that observes the same generation through the matching acquire can read it. The following helper keeps the data and epoch in `coherent(device)` storage and pairs each order with `mem_device`.

```metal
#include <metal_stdlib>

struct Observation {
    uint value;
    bool available;
};

static inline void publish(
    coherent(device) device uint* values,
    coherent(device) device metal::atomic_uint* epochs,
    uint at, uint generation, uint value)
{
    values[at] = value;
    metal::atomic_store_explicit(epochs + at, generation,
        metal::memory_order_release, metal::mem_flags::mem_device);
}

static inline Observation observe(
    coherent(device) const device uint* values,
    coherent(device) const device metal::atomic_uint* epochs,
    uint at, uint generation)
{
    const uint seen = metal::atomic_load_explicit(epochs + at,
        metal::memory_order_acquire, metal::mem_flags::mem_device);
    return seen == generation ? Observation{values[at], true} : Observation{0u, false};
}
```

Initialize epochs to an unpublished value and lease each slot to one producer per generation. Distinguish rollover from an old live generation and hold each payload until its last reader retires. A permitted observer can defer missing work instead of waiting. An ordered later dispatch is the completion boundary when the consumer needs every producer's result. Coherent textures use `memory_coherence_device` where supported. A read–write texture's `fence()` gives the specified same-invocation ordering through that texture. [Coherence qualifiers](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=123), [Acquire/release memory model](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=300), [Ordered atomic signatures](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=303).

## Sampling, fragment locality, and generated geometry

Disentangle sampling footprint from the texture's backing representation. `access::sample` enables eligible filtering, `access::read` addresses discrete texels, and `access::read_write` exposes a different read and store contract. `sample(..., level(lod))` specifies a mip, while `gradient2d` supplies the transformed footprint when implicit derivatives would be invalid in divergent control flow. `gather` returns the selected component across the filter neighborhood. `sample_compare` filters depth comparisons instead of comparing a filtered depth. `coord::pixel` and `coord::normalized` fix the unit system, and clamp-to-edge, zero, and border policies change the operator at its support boundary. Apple10 sampler `lodBias` and min/max `reductionMode` apply only to the supported sampling setup. Nearest or unmipmapped configurations can bypass reduction. [MSL sampler settings](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=46), [Texture operations](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=237), [Sampler reduction constraints](https://developer.apple.com/documentation/metal/mtlsamplerdescriptor/reductionmode).

A `[[color(N)]]` framebuffer fetch observes the current attachment location. `imageblock<T, imageblock_layout::explicit>` describes programmable per-pixel tile state, while implicit layout derives it from attachments. Raster-order groups give the specified ordering to competing accesses at the same pixel. For bounded order-independent transparency, maintain depth-ranked nearest fragments and accumulate an approximate far tail separately. Ordered insertion makes the retained depth set independent of arrival order when ties have a defined rule. Eviction without a tail loses far coverage. Composite premultiplied linear values back-to-front with `src + dst * (1 - src.a)`. Budget imageblock storage per sample and tile. A resolved target loses information needed by algorithms that require a particular MSAA sample. A rasterization-rate map changes the relationship between logical display positions and physical attachment addresses. Texture view pools change view creation costs while the views still share the backing allocation. [Imageblock transparency sample](https://developer.apple.com/documentation/metal/implementing-order-independent-transparency-with-image-blocks), [Rasterization-rate maps](https://developer.apple.com/documentation/metal/mtlrasterizationratemap), [Metal 4 texture view pools](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api).

A compacted visible meshlet stream can feed an indirect object dispatch. Let a small bounds pass classify candidates and leave detailed geometry and materials in independent storage. The `[[object]]` stage passes a bounded `object_data` payload and uses `mesh_grid_properties.set_threadgroups_per_grid` to emit mesh threadgroups. Omitting the call emits no groups. `[[mesh]]` cooperatively populates `mesh<V, P, MaxV, MaxP, topology::triangle>` through `set_vertex`, `set_index`, `set_primitive`, and `set_primitive_count`. Compile the size bounds into the layout and quantify occupancy effects across selected meshlet sizes. A later `MTLIndirectCommandBuffer` consumer reads command storage and follows addresses to geometry, materials and pipelines. The command generation dependency and the lifetime of those addresses both survive CPU encoding. Legacy tessellation belongs to the Metal 3 model in the feature table. Mesh render pipelines have special restrictions on ray tracing and function-pointer linkage. [MSL mesh types and limits](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=74), [Object and mesh functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=130), [ICBs and compute passes](https://developer.apple.com/documentation/metal/compute-passes), [Mesh capability footnotes](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6).

Vertex pulling derives addresses using `[[vertex_id]]` or `[[instance_id]]` and suits encoded geometry that a vertex descriptor cannot express. Per-view amplification adds output mappings for viewports and layers. `[[flat]]` transports a primitive's selected value. `[[center_perspective]]`, `[[centroid_perspective]]`, and `[[sample_no_perspective]]` distinguish where interpolation runs and whether it corrects perspective. Where supported, `[[barycentric_coord]]` and `metal::vertex_value<T>` expose weights and the original per-vertex values for explicit interpolation. Transport per-primitive classification in a primitive record when it belongs to the mesh rather than a vertex varying. [MSL barycentrics and per-vertex inputs](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=73), [Interpolation attributes](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=176).

## Ray traversal and shading continuations

`MTLPrimitiveAccelerationStructureDescriptor` defines geometry, while `MTLInstanceAccelerationStructureDescriptor` defines transforms, masks, flags and instance routing offsets. `MTL4IndirectInstanceAccelerationStructureDescriptor` lets a GPU-generated instance stream supply addresses for an eligible build. Refit preserves topology within the descriptor contract, rebuild can change it, and compaction copies into sized storage after a size query. Primitive payloads embedded in the structure trade larger builds and residency for fewer dependent metadata reads. A procedural bounding box must conservatively enclose its primitive. Its intersection function reports a distance in the traversal ray's original parameterization. [Acceleration structures](https://developer.apple.com/documentation/metal/ray-tracing-with-acceleration-structures), [Per-primitive data](https://developer.apple.com/documentation/metal/improving-ray-tracing-data-access-using-per-primitive-data), [Acceleration structure performance](https://developer.apple.com/videos/play/wwdc2023/10128/).

| Mechanism | Callable contract |
|---|---|
| `intersector<instancing, triangle_data>` | Traverses compatible structures and provides the result fields associated with the tags |
| `intersection_query<...>` | Exposes candidate iteration and explicit commitment. Keep persistent effects tied to the committed result where required |
| `[[intersection(triangle, triangle_data, instancing)]]` | Candidate acceptance for triangles. The tagged table controls the callable ABI. A compatible triangle function can return `bool` |
| `[[intersection(bounding_box, ...)]]` | Runs a procedural test. Result attributes `[[accept_intersection]]` and `[[distance]]` describe acceptance and the hit parameter |
| `[[payload]]` in `ray_data` | Carries traversal-supplied data across candidate calls. Mutation during a rejected candidate can persist |
| `intersectionFunctionTableOffset` | Shape and instance routing select candidate functions. Keep linked functions and reachable resources valid for traversal |
| `function_id` and `get_function_id()` | MSL 4.1 adds the result field and reference accessor when `intersection_function_buffer` is among the tags |

[MSL acceleration-structure and traversal types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=60), [MSL result and result-reference types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=64).

A visibility ray can request any accepted hit and classify opaque geometry so traversal can bypass programmable acceptance. A closest-hit ray produces a surface interaction with geometric and shading frames, barycentrics, material identity, and texture footprints or explicit LOD. Reuse that record for static material specialization or a linked visible-function table. A wavefront schedule can compact and sort continuations by material to recover coherent shading. A megakernel avoids continuation writes, extra passes and sorting, while live ray and shading state can lower occupancy. The work distribution, payload bytes, and cache reuse determine where a boundary pays.

## Cooperative matrices, tensor views, and block scaling

A native matrix is a per-invocation value. `simdgroup_float8x8` and `simdgroup_half8x8` distribute fragments over a SIMD group. `simdgroup_load`, `simdgroup_store`, and `simdgroup_multiply_accumulate` define the supported mapping between memory and fragments. Avoid assuming a lane-element layout. TensorOps describes a larger cooperative operation across its specified execution scope and can keep an output fragment distributed until an epilogue consumes it. [MSL SIMD-group matrices](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=212), [Metal Performance Primitives](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf).

| Representation | Consequence |
|---|---|
| `tensor<device T, dextents<int, R>, tensor_handle>` | Non-owning view with runtime extents and an external descriptor. Use `extents` to express static dimensions where the operation can specialize |
| `tensor_inline` | Stores the descriptor in the view. The payload still belongs to its original allocation |
| `tensor_offset` and `.slice(...)` | A handle can carry origin offsets. A slice changes local coordinates and can express static subview extents. Quantized planes impose origin and size alignment |
| `MTLTensorExtents` | Innermost dimension first. Row-major M×K uses `[K, M]` and strides in elements, so padding appears in the second stride |
| `tensor_blockwise` | MSL 4.1 tensor tag for auxiliary block scaling. Legal element/scale combinations, block axes and packing belong to the operand type and operator contract |
| `MTLTensorBufferAttachments` | Data and auxiliary planes can have separate backing allocations and offsets. Keep both planes resident and include both in resource dependencies |
| `MTLTensorPlaneTypeScales` | OS 27 scale plane uses `MTLTensorDataTypeMetalFloat8UE8M0` and block factors `[32, 1, …]` for the documented representation |

[MSL tensor types and tags](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=86), [Tensor limits and packed layout alignment](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=17), [Apple block-scale example](https://developer.apple.com/videos/play/wwdc2026/330/).

One output tile owns a row band of A, a column band of B, and the full K reduction for that region. Shape and cooperative scope are template inputs. Origin is a runtime function of the output threadgroup coordinate. The three slices preserve the underlying strides.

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

Bind A `[K, M]`, B `[N, K]`, and C `[N, M]` through their `MTLTensor.gpuResourceID` at the corresponding argument-table buffer slots. Use full groups of four SIMD groups, the pipeline's required shape, and supported edge slices. For structured K blocking, `multiply_accumulate` retains prior contributions while `multiply` overwrites. A split-K schedule writes partial outputs and merges them when M and N leave too few independent tiles. A cooperative output can instead stay resident through bias, activation, conversion or layout epilogues. Keeping a second result live through a long epilogue can spill or reduce occupancy. Morton tile traversal improves neighborhood locality without imposing execution order. `interleave(ushort2) -> uint` and `deinterleave(uint) -> ushort2` supply MSL 4.1 bit interleaving, with corresponding 8- and 32-bit component overloads. [Apple inline TensorOps sample](https://developer.apple.com/documentation/metal/running-inline-ml-operations-in-a-shader-with-metal-4), [MPP tiling and epilogues](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=6), [MSL integer functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=202).

The acceleration envelope depends on operation, element types, layouts and cooperating scope. Apple M5 and A19 GPU neural accelerators are distinct from the Neural Engine selected by some model workloads. `int4b_format` and `uint4b_format` arrive for tensors with SDK 26.4. MSL 4.1 adds `int2b_format`, `uint2b_format`, `metal_fp4_e2m1_format`, `metal_fp8_e4m3_format`, and `metal_fp8_e5m2_format` to the documented formats. Scalar access to packed payloads uses the declared packing granularity. `metal_fp8_ue8m0_format` supplies an unsigned exponent-only scale. Transposing a view without transforming the scale indexing can move the block interpretation to the wrong logical axis, corrupting results even when data and scale allocation sizes are correct. [MSL format and tensor tables](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=87), [TensorOps acceleration on M5 and A19](https://developer.apple.com/videos/play/tech-talks/111432/).

## Online softmax and split attention

For a nonempty interval of finite logits `xᵢ` and values `vᵢ`, store `m = max(xᵢ)`, `d = Σ exp(xᵢ − m)`, and `n = Σ exp(xᵢ − m) vᵢ`. For two intervals set `m = max(mₐ,mᵦ)`, scale both parts by their `exp(mᵢ − m)`, then add. The representation supports the same operation for tiled folding, SIMD or threadgroup reduction, and split-KV combining. Use an explicit empty state for fully masked splits. The combine is associative in real arithmetic. Distinct trees and math modes change the rounded result.

```metal
#include <metal_stdlib>

struct SoftmaxPartial {
    float maximum;
    float denominator;
    float4 numerator;
};

static inline SoftmaxPartial merge(SoftmaxPartial a, SoftmaxPartial b) {
    if (a.denominator == 0.0f || b.denominator == 0.0f) {
        return a.denominator == 0.0f ? b : a;
    }
    const float maximum = metal::max(a.maximum, b.maximum);
    const float a_scale = metal::exp(a.maximum - maximum);
    const float b_scale = metal::exp(b.maximum - maximum);
    return {
        maximum,
        metal::fma(a_scale, a.denominator, b_scale * b.denominator),
        metal::fma(float4(a_scale), a.numerator, b_scale * b.numerator)
    };
}

[[kernel]] void combine_attention_splits(
    const device SoftmaxPartial* partials [[buffer(0)]],
    device float4* output [[buffer(1)]],
    constant uint& split_count [[buffer(2)]],
    uint row [[thread_position_in_grid]])
{
    const device SoftmaxPartial* first = partials + size_t(row) * split_count;
    SoftmaxPartial merged{0.0f, 0.0f, float4(0.0f)};
    for (uint split = 0; split < split_count; ++split) {
        merged = merge(merged, first[split]);
    }
    output[row] = merged.denominator > 0.0f
        ? merged.numerator / merged.denominator : float4(0.0f);
}
```

Dispatch exactly one invocation per row and provide a complete interval of partials for each. Normalize only after combining. Two splits with maxima `log(2)` and `0`, denominators `1` and `1`, and scalar numerators `3` and `9` produce `(3 + 9/2) / (1 + 1/2) = 5`. Averaging the independently normalized outputs gives `6`. Downstream normalization can retain `m + log(d)` for nonempty rows. In a wider combine, perform a SIMD maximum over valid split maxima before summing the rescaled denominators and numerators. Specify NaN and infinity semantics separately when such logits are admissible. [FlashAttention formulation](https://arxiv.org/abs/2205.14135), [Online softmax](https://arxiv.org/abs/1805.02867).

For prefill, tile QK, cull fully masked causal tiles, apply element masks at the boundary, and carry the rescaled value sum into the V product. For decode with one query row, independent K/V splits can recover parallelism at the cost of partial traffic and another combine. Specialize QK depth and V width independently. Strided views and distinct prefix/suffix cache segments can preserve layout while masks use logical token positions. A register or cooperative-tensor epilogue can consume the normalized result before writing it. The live fragments, score masks, softmax state, and output determine occupancy after fusion removes the full Q×K intermediate. [MLX Metal attention dispatch](https://github.com/ml-explore/mlx/blob/v0.33.0/mlx/backend/metal/scaled_dot_product_attention.cpp), [TensorOps shader integration](https://developer.apple.com/videos/play/wwdc2026/330/).

## Model execution and temporal state

`MPSMatrixMultiplication` evaluates `C = α op(A) op(B) + β C` over matrix descriptors with byte strides. MPSGraph consumes an operator graph. In-shader Metal Performance Primitives can keep a cooperative intermediate in the producer, while the Metal 4 machine-learning encoder schedules a compiled model on the GPU timeline and lets the system select the execution engine. Use that boundary for larger trained networks, and use TensorOps for supported local operations whose inputs and outputs can stay in one shader. [MPS matrix multiplication](https://developer.apple.com/documentation/metalperformanceshaders/mpsmatrixmultiplication), [Metal model execution](https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline), [Real-time neural rendering](https://developer.apple.com/videos/play/wwdc2026/359/).

`metal-package-builder` prepares a Core ML model for compilation into a Metal library. Select the model export through `MTL4LibraryFunctionDescriptor` and specialize dynamic input dimensions in `MTL4MachineLearningPipelineDescriptor`. Reflect `MTLTensorBinding` for each index, shape, datatype and layout. The feature table lists additional stride constraints for `MTLTensorUsageMachineLearning`, with unit innermost stride and the prescribed alignment on the next dimension. Lease a heap sized by `intermediatesHeapSize` through `dispatchNetwork(intermediatesHeap:)` and order consuming stages after `MTLStageMachineLearning`. Cache concrete pipelines by model and specialized shapes. A learned tone mapper's exposure convention, channel layout, transfer domain, history and temporary heap occupy distinct contracts. Recurrent outputs are dependencies of the next frame even when the old inference scratch can be reused. [Metal ML encoder](https://developer.apple.com/documentation/metal/mtl4machinelearningcommandencoder), [Tensor feature limits](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=17).

MetalFX neural denoising and temporal upscaling consume history, motion, jitter, depth and exposure in effect-specific formats and units. A camera cut or discontinuous projection requires the designated history reset. OS 27's redesigned MetalFX temporal upscaler uses Neural Engine and GPU Neural Accelerators on supported M5 Pro and M5 Max paths. Device support, effect descriptors, and MSL version determine different aspects of availability. [WWDC26 Metal guide](https://developer.apple.com/wwdc26/guides/metal/), [Temporal rendering inputs](https://developer.apple.com/videos/play/wwdc2026/359/).

## Compiler phases, linkage, and GPU artifacts

| Input or artifact | Decision it records |
|---|---|
| `metal -c` and `metal -S -emit-llvm` | AIR object and textual IR forms. Inspect address-space lowering, inlined policies, register-independent expressions and surviving calls |
| `.metallib` | Linked shader library containing functions and metadata. Library load can leave pipeline linking and GPU translation to a later phase |
| `MTL4SpecializedFunctionDescriptor` | Library function plus function constants for the concrete variant |
| `MTL4StaticLinkingDescriptor`, `MTL4PipelineStageDynamicLinkingDescriptor` | Link inputs and dynamic callables for eligible stages. Include linked code identity in the pipeline key |
| `MTL4PipelineOptions.shaderReflection` | Reflection for the resulting pipeline. Use indices, offsets, alignment, and size to interpret an interface whose reflected names are shared across variants |
| `MTLPixelFormatUnspecialized`, `MTL4BlendStateUnspecialized` | Attachment fields reserved for flexible pipeline specialization. Derive each variant from the original and fill only deferred fields |
| `MTL4PipelineDataSetSerializer` | Capture descriptors, binaries, or both. Serialize an archive or the pipeline script used by `metal-tt` |
| `MTL4Archive`, `MTL4CompilerTaskOptions.lookupArchives` | Supply compatible compiled GPU functions at pipeline creation. Coverage depends on the actual descriptors, variants, target and archive contents |

[Metal libraries](https://developer.apple.com/documentation/metal/metal-libraries), [Metal 4 compiler API](https://developer.apple.com/documentation/metal/using-the-metal-4-compilation-api), [Pipeline serialization](https://developer.apple.com/documentation/metal/mtl4pipelinedatasetserializer), [Flexible render pipeline specialization](https://developer.apple.com/documentation/metal/mtl4compiler/newrenderpipelinestatebyspecializationwithdescriptor%3Apipeline%3Acompletionhandler%3A).

```bash
xcrun -sdk macosx metal -std=metal4.1 -mmacosx-version-min=27.0 -S -emit-llvm kernels.metal -o kernels.ll
xcrun -sdk macosx metal -std=metal4.1 -mmacosx-version-min=27.0 -c kernels.metal -o kernels.air
xcrun -sdk macosx metallib kernels.air -o kernels.metallib
xcrun -sdk macosx metal-tt kernels.metallib pipelines.mtlp-json -target air64-apple-macosx27.0 -o pipelines.binary.metallib
```

Keep source flags and runtime `MTLCompileOptions` equivalent for a given shader contract. `--config` can share driver options across translation units, with `<CFGDIR>` paths relative to the config. `metal-source -flatbuffers=json` extracts serialized pipeline scripts and library IR from compatible archives. `metal-lipo -archs` enumerates architecture slices. For target code inspection, `metal-tt -arch` selects a concrete architecture from a pipeline description, and `metal-objdump -h -s --section=__compute` exposes the compiled compute section. MSL 2.4 permits recursive calls in compute. A tail-looking recurrence can contain real calls in AIR and consume a stack. Inspect the lowered recurrence and favor a bounded iterative schedule when recursion adds no representational value. [Apple custom pipeline scripts](https://developer.apple.com/documentation/metal/compiling-binary-archives-from-a-custom-configuration-script), [Harvesting archived pipelines](https://developer.apple.com/documentation/metal/creating-binary-archives-from-device-built-pipeline-state-objects), [Compiler and linker options](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=19), [Compute recursion](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=13).

Metal Shader Converter 4.0 beta translates DXIL through `metal-shaderconverter` or `libmetalirconverter`. The beta adds two-dimensional compute derivatives and enables NaN/Inf optimization by default. The 3.1 line added the converter library on iOS, and 3 added function constants, framebuffer fetch and intersection function buffers. The documented full runtime baseline combines Tier 2 argument buffers with macOS 14 or iOS 17. Preserve the translated resource ABI and account for changed derivative and special-value assumptions in the pipeline key and algorithm. [Metal Shader Converter download and version history](https://developer.apple.com/metal/shader-converter/).

## Floating-point contracts and observation

Arithmetic rewrites, transcendental approximation, narrowing casts, and texture stores have independent controls. A compensated transform depends on a sequence of rounded operations. An explicit `metal::fma` supplies a single rounding. Distributed reduction order and storage conversion remain separate from either control.

| Control | Effect |
|---|---|
| `-fmetal-math-mode=fast` | Permits reciprocal substitution, reassociation, aggressive contraction and assumptions excluding NaN, Inf and signed zero |
| `-fmetal-math-mode=relaxed` | Retains the specified NaN and Inf behavior while allowing transforms that can erase the rounding residual in a compensated sum |
| `-fmetal-math-mode=safe` | Preserves arithmetic grouping against unsafe reassociation. Handles contraction within expressions under the scoped contraction setting |
| `-fmetal-math-fp32-functions=precise` | Selects precise FP32 functions independently of mode. `metal::fast::` and `metal::precise::` explicitly select eligible per-call implementations |
| `#pragma METAL fp math_mode(safe)` and `#pragma METAL fp contract(off)` | Apply local expression policy. An independently defined helper retains its own policy. `contract(on)` permits within-statement contraction and `contract(fast)` permits cross-statement contraction |
| `-fmetal-rtz-fp-conversion` | Changes eligible MSL 4.1 narrowing conversions from nearest-even to toward-zero. Host source compilation uses `MTLCompileOptions.floatingPointConversionRoundingMode` |
| `-ftexture-write-rounding-mode=native\|rte\|rtz` | Controls texture-store rounding for supported format and GPU combinations. It operates after shader arithmetic and type conversion |
| `-fpreserve-invariance` and `[[invariant]]` | Preserve specified vertex calculations across compatible pipelines at the cost of restrictions on transformation |
| `-fmax-total-threads-per-threadgroup=N` and `[[max_total_threads_per_threadgroup(N)]]` | Supply a translation or function bound. The shader attribute takes precedence for that function |
| `-frequired-threads-per-threadgroup=X,Y,Z` and `[[required_threads_per_threadgroup(X,Y,Z)]]` | Specify an exact shape. The shader and pipeline descriptor requirements must agree where both supply it |
| `as_type<T>(value)` | Reinterprets a compatible bit representation. A numerical conversion would instead change that representation |

[MSL compilation and floating-point modes](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=15), [Geometry constraints](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=127), [Host compiler options](https://developer.apple.com/documentation/metal/mtlcompileoptions).

TwoSum returns the rounded sum and a residual under nearest-even arithmetic, with no overflow and with the required behavior for subnormal values. For `a = 16777216` and `b = 1`, the residual is `1` even though the rounded sum equals `a`. Reassociation can erase the residual. For a product, `metal::fma(a, b, -product)` can recover the residual of a separately rounded product under the corresponding numerical assumptions. [MSL function accuracy and arithmetic](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=205), [GPU family denormal support](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6).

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

| Observation | What to compare |
|---|---|
| AIR and target GPU output | Surviving calls, uniform work lifted into a constant program, unrolling, conversion sequence and addressed spaces for the same specialization and architecture |
| Shader cost graph and counters | Load/store traffic, active lanes, measured register and threadgroup usage, spills, occupancy and the actual limiter after fusion |
| `MTL4CounterHeap` and commit feedback | Named GPU timestamps, overlap and end-to-end latency. Resolve counters with the documented CPU or blit-stage ordering. Overlapping stage intervals are unsuitable for additive timing |
| `gpucapture` and `gpudebug` on macOS 27 | Capture a workload, navigate a `.gputrace`, inspect resources and pipeline state, and compare dependency and replay evidence. Source-aware debugging uses line/source records such as `-gline-tables-only` and `-frecord-sources` |
| `metalperftrace` and Metal system trace | Inspect historical performance metrics or CPU/GPU scheduling, and distinguish cold compilation, submission overhead and steady-state GPU work |

[Metal developer tools](https://developer.apple.com/metal/tools/), [Interactive `gpudebug` commands](https://developer.apple.com/documentation/xcode/debugging-with-interactive-command-line-tools), [Metal performance trace workflow](https://developer.apple.com/videos/play/wwdc2026/388/?time=497), [Counter heap resolution](https://developer.apple.com/documentation/metal/mtl4commandbuffer/resolvecounterheap%28_%3Arange%3Abuffer%3Afencetowait%3Afencetoupdate%3A%29).
