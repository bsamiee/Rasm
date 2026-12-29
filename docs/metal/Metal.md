# [METAL]

What Metal 4.1, its host API and Apple's GPUs guarantee, and where they differ. Use [functional Metal](../functional/Metal.md) for the shape of shader code and [surfaces](Surfaces.md) for materials.

## [01]-[FAMILIES]

Deployment targets of macOS 27 and iOS 27 select MSL 4.1, and `__METAL_VERSION__` is `410`. Language, operating system, command model and hardware family are separate limits. MSL 4.1 reads, generic pointers and ordered atomics run from Apple7. Query `supportsFamily(.metal4)` for the Metal 4 command model. [GPU feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=2).

| [INDEX] | [FAMILY] | [MACS] | [FIRST_CAPABILITIES]                                                                 |
| :-----: | :------- | :----- | :----------------------------------------------------------------------------------- |
|  [01]   | Apple7   | M1     | SIMD reductions and matrices, mesh shading, float and ordered atomics, tensors       |
|  [02]   | Apple8   | M2     | SIMD shift and fill, lossy compression, placement sparse resources                   |
|  [03]   | Apple9   | M3, M4 | 64-bit atomics, intersection function buffers, indirect mesh draws, denoised scaling |
|  [04]   | Apple10  | M5     | Sampler LOD bias and reduction, cube atomics, `vertex_value`, neural accelerators    |
|  [05]   | Apple11  | M6     | Forward progress between SIMD groups, FP32 denormals, RGB texture buffers            |

Query `supports32BitFloatFiltering`, `supportsBCTextureCompression` and `supportsPlacementSparse` where a feature varies inside a family. Derive launches from the pipeline's `threadExecutionWidth`, `maxTotalThreadsPerThreadgroup` and `requiredThreadsPerThreadgroup`, as kernels on one device differ.

## [02]-[METAL_4]

MSL 4.0 moved to C++17, and 4.1 adds ordered memory, generic pointers and clamped reads. Rows below run from Apple7 unless they name a family:

| [INDEX] | [FEATURE]                                            | [REPLACES]                                                      |
| :-----: | :--------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `read(edge, int2, int2)` with a clamping sampler     | Coordinates clamped by hand. Offsets stay in `-8...7`           |
|  [02]   | `block_read<2, 1>(edge, at)`, `value<0, 0>()`        | Separate reads of adjacent texels, in pairs along either axis   |
|  [03]   | `atomic_fetch_add(at, offset, value)` on a texture   | Atomic buffers beside an image that takes splats                |
|  [04]   | `const T*` without an address space                  | Copies of a helper for `thread`, `threadgroup` and `device`     |
|  [05]   | `memory_order_release`, `acquire`, `acq_rel`         | Sequentially consistent fences around relaxed atomics           |
|  [06]   | `threadgroup_barrier(flags, order, scope)`           | Barriers ordering more memory or threads than needed            |
|  [07]   | `threadgroup atomic<float>` with add and sub         | Fixed-point sums in threadgroup memory                          |
|  [08]   | `atomic<T, thread_scope_threadgroup>`                | Device scope for an atomic one threadgroup shares               |
|  [09]   | `new (place) device T{...}`                          | Field-by-field writes to a record in caller storage             |
|  [10]   | Program-scope `uint3 at [[thread_position_in_grid]]` | Position passed through each helper                             |
|  [11]   | `[[kernel, user_annotation("text")]]`                | Names a host parses. Read it from `MTLFunctionReflection`       |
|  [12]   | `pack_float_to_snorm10a2`                            | Biased encodings of a normal and its sign in one `uint`         |
|  [13]   | `[[kernel, persistent]]`                             | One dispatch per batch of irregular tasks                       |
|  [14]   | `metal::tensor`, `mpp::tensor_ops`                   | Hand-written matrix tiles                                       |
|  [15]   | `function_id` of an intersection                     | Material tables rebuilt from instance and geometry, from Apple9 |

Declarations that compile and then fail pipeline creation:

| [INDEX] | [DECLARATION]                                                   | [REFUSED]                   | [USE]                               |
| :-----: | :-------------------------------------------------------------- | :-------------------------- | :---------------------------------- |
|  [01]   | `interleave`, `deinterleave`                                    | M4, `metal-tt` on every GPU | Shifts and masks                    |
|  [02]   | `atomic_wait_explicit_simdgroup`, `atomic_notify_all_simdgroup` | Below Apple11               | Ordered passes                      |
|  [03]   | `critical_section(predicate, body)`                             | Below Apple11               | SIMD reservation through one atomic |
|  [04]   | `yield_simdgroup`                                               | Below Apple11               | Ordered passes                      |

`metal::array` declares no structured bindings, so return a record where callers name the parts. [Specification](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

## [03]-[ADDRESS_SPACES]

`const device T*` reads buffer storage and `constant T&` a separate read-only space. Entry points name a concrete space for each pointer, and helpers take generic ones. `constant`, `threadgroup_imageblock`, `object_data` and `ray_data` stay explicit. An unqualified member function also has a generic `this`:

```metal
struct Partial {
    float sum;
    uint count;

    auto mean() const -> float { return sum / float(count); }
};

static inline auto merged(const Partial* first, const Partial* second) -> Partial { return {first->sum + second->sum, first->count + second->count}; }
```

- `merged(&own, &rows[index])` combines a local value with a device row. The caller chooses the storage of the result
- `static_cast<device T*>(p)` needs device provenance, and `addrspace_cast<device T*>(p)` returns null on a mismatch
- Inlining resolves the space where provenance is visible. A call left out of line tells spaces apart while it runs
- Separate `device` arguments of an entry point designate disjoint ranges. Program-scope bindings give no such promise, so order accesses to both
- `metal::uniform<T>` promises one value for the whole draw or dispatch. A result one SIMD group shares cannot make that promise
- Buffer, texture and sampler slots number separate tables. `[[id(n)]]` indexes an argument buffer and `[[threadgroup(n)]]` host-sized scratch
- `[[position]]` is a clip coordinate leaving the vertex stage and a raster coordinate entering the fragment stage

Allocating `new`, `delete`, `virtual`, `dynamic_cast`, exceptions and `noexcept` stay outside the language, and recursion compiles in compute alone. [Generic pointers](https://developer.apple.com/documentation/metal/writing-reusable-gpu-functions-with-generic-pointers), [Restrictions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=13).

## [04]-[SEPARABLE_STENCIL]

Coefficients of `(1 + z)⁴` are `1, 4, 6, 4, 1`. For an odd sequence of length `N` the origin is `N / 2`, tap `i` reads `i − N / 2`, and the sum of the weights normalizes. One sequence decides them:

```metal
#include <metal_stdlib>

constexpr constant metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);

template <typename Read, uint Count, uint... Tap>
static inline auto convolved(const Read read, const thread uint (&weights)[Count], const metal::integer_sequence<uint, Tap...>) -> float4 {
    return (... + (float(weights[Tap]) * read(int(Tap) - int(Count / 2U)))) / float((... + weights[Tap]));
}

template <typename Component, int X, int Y>
[[kernel, user_annotation("binomial")]] void blur(metal::texture2d<Component, metal::access::read> source [[texture(0)]],
    metal::texture2d<Component, metal::access::write> target [[texture(1)]],
    const uint2 at [[thread_position_in_grid]]) {
    constexpr uint weights[] = {1U, 4U, 6U, 4U, 1U};
    const auto read = [&](const int tap) { return float4(source.read(edge, int2(at), int2(X, Y) * tap)); };
    target.write(metal::vec<Component, 4>(convolved(read, weights, metal::make_integer_sequence<uint, 5U>{})), at);
}

template [[host_name("blur_x_half")]] [[kernel]] void blur<half, 1, 0>(metal::texture2d<half, metal::access::read>, metal::texture2d<half, metal::access::write>, uint2);
template [[host_name("blur_y_half")]] [[kernel]] void blur<half, 0, 1>(metal::texture2d<half, metal::access::read>, metal::texture2d<half, metal::access::write>, uint2);
```

- Template arguments select the shader's type, and the bound pixel format decides storage and conversion
- Clamping covers the coordinate alone. Mip level, slice and face must be valid
- Add displacements beyond the offset range to the signed coordinate
- `(... + e)` groups from the first term and `(e + ...)` from the last, and `(float4(0.0F) + ... + e)` accepts an empty pack
- Separate passes of radius `R` read `2(2R + 1)` taps. A fused tile of `W × H` keeps `W × (H + 2R)` results in threadgroup memory instead

## [05]-[REPRESENTATION_AND_RESIDENCY]

Culling can stream 16-byte spheres in an array of their own and hand indices to a pass that gathers richer records. Striding through whole instance records enlarges the working set of the test. Compute traffic from field sizes, stride and reuse.

| [INDEX] | [BOUNDARY]           | [CONSEQUENCE]                                                                               |
| :-----: | :------------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Shared fields        | `float3` is 16 bytes, `packed_float3` 12 with alignment 4, `float3x3` 48 in aligned columns |
|  [02]   | Host records         | Size, alignment, offsets and stride agree. Swift imports the C declaration                  |
|  [03]   | Argument buffer      | Holds `gpuAddress` and `gpuResourceID`, 8 bytes each. Allocations it reaches need residency |
|  [04]   | `MTL4ArgumentTable`  | Bindings are copied at a draw or dispatch, and the bytes behind them stay live              |
|  [05]   | `MTLTextureViewPool` | Views by index from `baseResourceID`, with no object per mip or slice                       |

- Retain each owner until its last dependent access, and commit an `MTLResidencySet` holding everything reached through records
- Keep the `MTL4CommandAllocator` until GPU completion, then reset it for the next recording. Give each recording its own `MTL4CommandBuffer`, including when lending it to MetalFX. Reusing a buffer across a change in frame format crashed GPU validation during heap tracking
- Read a result on the CPU after successful feedback of the pass that wrote it. A failed producer invalidates what depends on it
- Attachments with no reader outside their pass are `.memoryless`, and take neither `.load` nor `.store`
- Below Apple10, `shaderWrite`, `pixelFormatView` and `unknown` usage can rule out lossless compression. Attachment writes need no `shaderWrite`

[Metal 4 core API](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api), [Residency sets](https://developer.apple.com/documentation/metal/simplifying-gpu-resource-management-with-residency-sets), [Texture optimization](https://developer.apple.com/documentation/metal/optimizing-texture-data).

### [05.1]-[QUEUE_MEMORY]

On an `MTL4CommandQueue`, each library keeps its own scratch allocations and prepared resources. A simulation world keeps planes between steps. The scheduler also reuses command slots. When the host reports too little room or Metal declines an allocation, the scheduler asks each cache on that queue to release idle storage once, then asks for room again before retrying. A stream, a live simulation lease or an outstanding command keeps its storage.

Each copy of the scheduler finds the same list by selector on the queue, independently of the clock. The list holds a C function and context per registration. A change of layout takes a new selector. A request copies the list under its lock and takes one registration at a time after unlocking. Closing removes the registration and clears its context under the same lock a call holds, before the cache releases its members. Allocation and calls into the host run outside cache locks.

### [05.2]-[FIRST_DISPATCH]

A compute pass starts with one threadgroup where the kernel can move its origin. The compiler's bindings and the axes named by the plan decide which cuts work. An indirect dispatch runs whole, with the maximum grid stated in the pass.

When the smallest part spans several groups and has no timing of its own, both `prepare` and `run` ask the planner for smaller pictures. They halve the longer side and measure matching passes on blank storage, from small to large. The pass must keep its position, kernel specialization, unit and group settings. The real run supplies the final timing. A caller can go straight to `run`.

If a plan cannot shrink an indivisible pass, or a schedule has the pass alone, its first launch runs in a command of its own. Its duration is unknown until that command ends. A part that exceeds the pace's `command` target runs alone and the queue allows the corresponding rest before the next command. When a measurement puts the smallest part above `timeout`, the scheduler returns `unsupported` with the kernel name before sending it.

`record` submits no trials. Without `next` the predicted time of all the work must fit one buffer. With `next` an indivisible part can take a buffer of its own. The recorder refuses unmeasured compute work before it writes any commands.

## [06]-[ORDERING]

Metal 4 tracks no hazards, and submission order lets work overlap. Order every overlap with a write by allocation, range, stage and access, the last read before storage takes another view included:

| [INDEX] | [SCOPE]                 | [MECHANISM]                                                                      |
| :-----: | :---------------------- | :------------------------------------------------------------------------------- |
|  [01]   | SIMD group              | Permutations exchange registers, and `simdgroup_barrier` orders memory           |
|  [02]   | Threadgroup             | `threadgroup_barrier` with the memory flags, order and scope the next step reads |
|  [03]   | Dispatches of one pass  | Encoder barrier from `.dispatch` to `.dispatch` with device visibility           |
|  [04]   | Passes of one queue     | Fence update and wait, or a producer or consumer queue barrier                   |
|  [05]   | Views of one heap place | Barrier with resource alias visibility                                           |
|  [06]   | Queues, CPU, processes  | `MTLEvent` between queues of a device, `MTLSharedEvent` elsewhere                |

Every thread of the group reaches each `threadgroup_barrier`. Threads of different threadgroups exchange records inside one dispatch through `coherent(device)` storage and a release and acquire on one atomic:

```metal
[[kernel]] void exchange(coherent(device) device metal::atomic_uint* epochs [[buffer(0)]],
    coherent(device) device uint* slots [[buffer(1)]],
    device uint* observed [[buffer(2)]],
    constant uint& generation [[buffer(3)]],
    const uint index [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const uint peer = count - 1U - index;
    slots[index] = index;
    metal::atomic_store_explicit(&epochs[index], generation, metal::memory_order_release, metal::mem_flags::mem_device);
    const bool published = metal::atomic_load_explicit(&epochs[peer], metal::memory_order_acquire, metal::mem_flags::mem_device) == generation;
    observed[index] = published ? slots[peer] : ~0U;
}
```

- Observing the published generation is what permits the read, and `?:` keeps the read behind it. `metal::select` evaluates both values and races
- Unpublished slots answer `~0U`, as nothing here waits. Clear old epochs before a generation repeats
- Textures take `memory_coherence_device`, and `fence()` orders one invocation's write before its own read
- Order that every publisher must see alike takes `memory_order_seq_cst` on every atomic involved

Waiting for another SIMD group needs a scheduler that runs it. Below Apple11 no declaration gives that guarantee, so a spin or a lock can hold the GPU for good. Split the producer and the consumer into ordered dispatches. A persistent kernel instead takes tasks from one counter until none remain, with `optimizeForPersistentKernel` on the descriptor and `recommendedPersistentThreadgroupsPerGrid` for its grid. [Forward progress](https://developer.apple.com/documentation/metal/mtlforwardprogressusage), [Atomic ordering](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=300).

Metal cannot cancel a committed buffer, and a compute loop can outlive its process. A caller's deadline ends its wait alone, so the submission and its resources stay alive. [Kernel outliving its process](https://github.com/ml-explore/mlx/issues/3830).

## [07]-[STABLE_COMPACTION]

`dispatchThreads` launches an exact grid with smaller groups at its edges, and `dispatchThreadgroups` launches full groups whose padding threads contribute the identity. `[[threads_per_threadgroup]]` reports the actual size of a group, and its `dispatch_` form the nominal one, which gives fixed strides at the edges. `[[thread_index_in_simdgroup]]` is a physical lane, while a prefix sum of ones numbers the active lanes densely. The source lane of a `simd_shuffle` must be active.

Each packet here covers 32 consecutive spheres, and bit `i` records whether its sphere `i` is visible. Launch one SIMD group per threadgroup of `rank_packets`. `fold` and `Steps` are the bounded loop of [functional Metal](../functional/Metal.md#04-iteration):

```metal
constexpr constant uint packet_spheres = 32U;

[[kernel]] void rank_packets(const device float4* spheres [[buffer(0)]],
    device uint2* packets [[buffer(1)]],
    constant float4& plane [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint width [[threads_per_simdgroup]]) {
    const uint packet = group * width + metal::simd_prefix_exclusive_sum(1U);
    const uint first = packet * packet_spheres;
    const auto visible = [&](const uint bits, const uint offset) {
        const float4 sphere = spheres[first + offset];
        return bits | (uint(metal::dot(plane.xyz, sphere.xyz) + plane.w >= -sphere.w) << offset);
    };
    const uint bits = fold(Steps<packet_spheres>(metal::subsat(count, first)), 0U, [&](const uint offset, const uint held) { return visible(held, offset); });
    packets[packet] = uint2(bits, metal::simd_prefix_inclusive_sum(metal::popcount(bits)));
}

[[kernel]] void scan_packet_groups(const device uint2* packets [[buffer(0)]],
    device uint* bases [[buffer(1)]],
    constant uint& packet_count [[buffer(2)]],
    constant uint& rank_width [[buffer(3)]]) {
    const uint group = metal::simd_prefix_exclusive_sum(1U);
    const uint last = metal::min((group + 1U) * rank_width, packet_count) - 1U;
    bases[group] = metal::simd_prefix_exclusive_sum(packets[last].y);
}

[[kernel]] void scatter_packets(const device uint2* packets [[buffer(0)]],
    const device uint* bases [[buffer(1)]],
    device uint* indices [[buffer(2)]],
    const uint packet [[thread_position_in_grid]],
    const uint group [[threadgroup_position_in_grid]]) {
    const uint2 held = packets[packet];
    const uint end = bases[group] + held.y;
    fold(Steps<packet_spheres>(metal::popcount(held.x)), held.x, [&](const uint, const uint remaining) {
        indices[end - metal::popcount(remaining)] = packet * packet_spheres + metal::ctz(remaining);
        return remaining & (remaining - 1U);
    });
}
```

With SIMD width `W` of the rank pipeline, `P = ⌈count / 32⌉` packets and `G = ⌈P / W⌉` groups:
- Launch `P` threads in groups of `W` for the first and last kernels, and `G` threads in one SIMD group for the scan
- Past one SIMD group of `G`, scan tiles of the summaries, then their totals, and add the bases back
- Packets own the interval ending at `bases[group] + inclusive`. With `end` 10 and mask `0b10110`, sources 1, 2 and 4 land in 7, 8 and 9
- Their total is `bases[G − 1] + packets[P − 1].y`. Empty input launches nothing and has the total 0
- Put a dispatch barrier with device visibility between rank, scan and scatter
- Where output order is free, one relaxed atomic per SIMD group reserves its range and removes the scan

[SIMD functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=217).

## [08]-[FRAGMENT_FOOTPRINTS]

For a coordinate mapped by `A`, a pixel step becomes `A · ∂uv/∂x` and `A · ∂uv/∂y`. `gradient2d` takes these in normalized coordinates, and the sampler scales them by each texture's own size. Compute derivatives in uniform control flow and pass them to every later sample:

```metal
constant uint layer_count [[function_constant(0)]];

struct Surface_varying {
    float2 uv [[center_perspective]];
};

[[fragment]] half4 coat(const Surface_varying surface [[stage_in]],
    metal::texture2d<half> base [[texture(0)]],
    metal::sampler filter [[sampler(0)]],
    metal::texture2d_array<half> layers [[texture(1), function_constant(layer_count)]],
    constant metal::float2x2& mapping [[buffer(0)]]) {
    const float2 uv = mapping * surface.uv;
    const metal::gradient2d footprint(mapping * metal::dfdx(surface.uv), mapping * metal::dfdy(surface.uv));
    return half4(fold(Steps<8U>(layer_count), float4(base.sample(filter, uv, footprint)), [&](const uint layer, const float4 below) {
        const float4 above = float4(layers.sample(filter, uv, layer, footprint));
        return above + (1.0F - above.a) * below;
    }));
}
```

- `function_constant(layer_count)` keeps the binding for any value but 0, whose pipeline has no second texture and no loop
- Key a pipeline by entry point, constants, linked functions, attachment formats, sample count and device
- Layers hold premultiplied linear color from back to front. With `u = 1 − α`, `(a, u)` over `(b, v)` is `(a + u · b, u · v)` in any grouping
- `level(lod)` fixes a mip, `gather` returns one component of four texels, and `sample_compare` filters comparisons
- `clamp_to_zero` darkens a stencil at the border where `clamp_to_edge` repeats a texel

`[[stitchable]]` includes `[[visible]]` and adds graph metadata. A stitched graph shares a node between consumers and fixes its calls at link time, a control dependency orders nodes with effects, and types and address spaces agree at each edge. A `visible_function_table` picks a callee while the shader runs. Sorting work by material can replace those calls with specialized draws. [Function stitching](https://developer.apple.com/documentation/metal/mtlfunctionstitchinggraph).

## [09]-[TILE_STATE]

`[[color(n)]]` reads the attachment under the fragment, and `imageblock<T, imageblock_layout::explicit>` gives each pixel a record. `[[raster_order_group(n)]]` orders fragments of one pixel. Bounded transparency keeps the nearest `K` fragments by sorted insertion with a total rule for equal depth, whatever their order of arrival. The rest contribute the color `Σαᵢ Cᵢ / Σαᵢ` at coverage `1 − Π(1 − αᵢ)`, composited under the kept ones. Resolving loses single samples, and a rate map changes logical positions to physical ones. Within a pass no command can wait for the fragment or tile stage, so end the pass before reading its result.

Mesh pipelines take one index per object threadgroup from the compacted stream:
- One thread writes `MTLDispatchThreadgroupsIndirectArguments` at an address aligned to 4, and Apple9 draws from it
- `[[object]]` fills an `object_data` payload and calls `set_threadgroups_per_grid`. Without the call no mesh group runs
- `[[mesh]]` writes vertices, indices and primitives with distinct writers and publishes `set_primitive_count`. Declared maxima bound storage
- Per-primitive outputs hold the material, and `[[flat]]`, `[[center_perspective]]` and `[[sample_no_perspective]]` state interpolation
- Apple10 also encodes cull mode, winding, fill, depth clip, bias and depth-stencil state in an indirect command
- Function pointers and ray tracing in render pipelines exclude mesh stages

[Order-independent transparency](https://developer.apple.com/documentation/metal/implementing-order-independent-transparency-with-image-blocks), [Object and mesh functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=130).

## [10]-[RAY_VISIBILITY]

Primitive structures hold geometry, and instance structures place them with transforms, masks and function offsets. A refit keeps topology, a rebuild can change it, and compaction copies into sized storage. Records stored per primitive cost memory and save a dependent read. Candidate distances stay in the ray's own parameter, whatever the length of the direction in instance space.

Alpha contours linear over a triangle fit the corner alphas and a threshold in a 16-byte record:

```metal
#include <metal_raytracing>

struct Coverage {
    packed_float3 alpha;
    float cutoff;
};

[[intersection(triangle, metal::raytracing::triangle_data, metal::raytracing::instancing)]] bool cover(const device Coverage* coverage [[primitive_data]], const float2 uv [[barycentric_coord]]) {
    return metal::dot(float3(coverage->alpha), float3(1.0F - uv.x - uv.y, uv)) >= coverage->cutoff;
}
```

- Mark a triangle opaque when its whole interpolant clears the threshold, and leave out one that never reaches it
- `intersector` returns the accepted hit, and `intersection_query` hands each candidate to the caller, which commits it
- Writes to a `[[payload]]` survive a rejected candidate, so read shading state from the committed result
- With `intersection_function_buffer`, `set_base_id` picks the ray kind and `set_geometry_multiplier` the entries per geometry, from 4 bits each. For [one function per geometry](https://developer.apple.com/videos/play/wwdc2025/211/?time=1165), keep the default multiplier of one. Materials uses offset zero for triangles and one for relief boxes. Shadow and camera rays share the same entries
- `user_data` hands every function one pointer to records indexed by `[[geometry_id]]`, or by `[[function_id]]` where entries share geometry
- Compact surviving rays, group them by material where order is free, and scatter results to the original ray

[Ray tracing](https://developer.apple.com/documentation/metal/ray-tracing-with-acceleration-structures), [Tagged results](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=64).

## [11]-[COOPERATIVE_TILES]

Matrices of type `simdgroup_float8x8` spread over a SIMD group without telling which lane holds an element. TensorOps keep larger fragments across a stated scope: `execution_thread`, `execution_simdgroup`, or `execution_simdgroups<n>` with every SIMD group of the threadgroup. `convolution2d` runs at the last scope alone. All threads of the scope call `run`, and bias, activation or blending can act on the fragment before the one store.

This kernel blends dot products of row embeddings into a running Gram matrix. One group owns an output tile and its whole reduction:

```metal
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
#include <metal_stdlib>

[[kernel]] void gram_suffix(metal::tensor<device metal::metal_fp8_e4m3_format,
                                metal::dextents<int, 2>,
                                metal::tensor_handle,
                                metal::tensor_blockwise<metal::tensor_plane_scales, device metal::metal_fp8_ue8m0_format, 32, 1>> rows [[buffer(0)]],
    metal::tensor<device float, metal::dextents<int, 2>> gram [[buffer(1)]],
    constant int& first [[buffer(2)]],
    constant float2& blend [[buffer(3)]],
    const uint2 tile [[threadgroup_position_in_grid]]) {
    constexpr auto shape = mpp::tensor_ops::matmul2d_descriptor(16, 32, mpp::tensor_ops::dynamic_length_v<int>, false, true);
    const int2 origin = int2(tile) * int2(shape.n, shape.m);
    auto row_band = rows.slice(first, origin.y);
    auto column_band = rows.slice(first, origin.x);
    auto result = gram.slice(origin.x, origin.y);
    const mpp::tensor_ops::matmul2d<shape, metal::execution_simdgroups<4>> multiply;
    auto product = multiply.get_destination_cooperative_tensor<decltype(row_band), decltype(column_band), float>();
    auto previous = multiply.get_destination_cooperative_tensor<decltype(row_band), decltype(column_band), float>();
    multiply.run(row_band, column_band, product);
    previous.load(result);
    each(Steps<uint(shape.m * shape.n)>(uint(product.get_capacity())), [&](const uint index) {
        product.set(short(index), metal::fma(blend.x, product.get(short(index)), blend.y * previous.get(short(index))));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_device);
    product.store(result);
}
```

- Extents, strides and slice origins list the innermost dimension first. An aligned `first` slices whole blocks of 32 features with their scale
- Transposed copies compute their scales again for the new inner dimension
- Launch `⌈M / 32⌉ × ⌈M / 16⌉` groups of 4 full SIMD groups. Dynamic slices cover ragged edges, where `get` answers 0 and `set` does nothing
- Its barrier completes every read of the old tile before the group overwrites it
- Create the tensor with `MTLTensorBufferAttachments` for data and scale planes, and bind its `gpuResourceID` with `setResource(_:bufferIndex:)`
- Block-scaled formats are `int4b`, `uint4b`, `int2b`, `uint2b`, `fp4_e2m1`, `fp8_e4m3` and `fp8_e5m2`, and `fp8_ue8m0` holds scales alone
- OS 27 passes one operation's cooperative result to the next, without a store, a barrier and a load between them

[Tensors](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=87), [Primitives guide](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=6), [TensorOps](https://developer.apple.com/videos/play/wwdc2026/330/).

## [12]-[SPLIT_REDUCTION]

For logits `xᵢ` and vectors `vᵢ`, a part keeps `m = max(xᵢ)`, `d = Σ exp(xᵢ − m)` and `n = Σ exp(xᵢ − m) vᵢ`. Merging takes the shared maximum `M` and scales `d` and `n` by `exp(m − M)` before adding. Parts merge in any grouping, up to rounding:

```metal
struct Partial_softmax {
    float maximum;
    float denominator;
    float4 numerator;
};

[[kernel]] void combine_splits(const device Partial_softmax* parts [[buffer(0)]],
    device float4* output [[buffer(1)]],
    const uint2 at [[thread_position_in_grid]],
    const uint2 grid [[threads_per_grid]]) {
    const Partial_softmax part = parts[at.y * grid.x + at.x];
    const float scale = metal::precise::exp(part.maximum - metal::simd_max(part.maximum));
    const float denominator = metal::simd_sum(scale * part.denominator);
    const float4 value = metal::simd_sum(scale * part.numerator) / metal::max(denominator, 1.0F);
    static_cast<void>(metal::simd_is_first() ? (output[at.y] = value) : value);
}
```

Launch `splits × rows` threads in groups of `W × 1` with at most `W` splits, so one SIMD group holds a row. A nonempty row has a denominator of at least 1, and an empty one stores a common finite lower bound with zeros and answers 0. Averages of parts normalized apart are wrong: with denominators of 1, maxima `log 2` and `0` and numerators 3 and 9 give 5, and the average gives 6. For more splits, store the unnormalized parts and repeat in a later dispatch, dividing at the last level. [Online softmax](https://arxiv.org/abs/1805.02867).

## [13]-[MODELS_AND_METALFX]

`MTL4MachineLearningCommandEncoder` runs a compiled model on the GPU timeline and lets the system choose the engine. In-shader TensorOps keep intermediates in the kernel that made them. Pack a Core ML model with `metal-package-builder`, fix its dynamic dimensions in `MTL4MachineLearningPipelineDescriptor`, and lease a placement heap of `intermediatesHeapSize` until the stages reading the result finish. Recurrent outputs live beyond that heap.

MetalFX reads color, depth, motion and jitter with its own units and formats:
- Temporal effects keep history. Reset it for the first frame, a camera cut, a changed size and a frame after a fault
- `jitteredMotionVectorsEnabled` and `outputResolutionMotionVectorsEnabled` accept motion that includes the jitter or has the output's size
- Content offsets and sizes on the scaler and interpolator select regions of larger textures, so one allocation serves every resolution
- Denoised scaling also reads normal, roughness, diffuse and specular albedo. Behind glass and in a mirror these belong to the surface seen there
- Frame interpolators keep their previous frame when `requiresPrevColorTexture` is off, and undo lens distortion through `distortionTexture`
- `fence` on the effect orders it with other passes, and its `…TextureUsage` properties state the least usage of each input

[Machine learning passes](https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline), [Metal in 2026](https://developer.apple.com/wwdc26/guides/metal/).

## [14]-[LOWERING_AND_ARCHIVES]

Compilation with `metal -c` writes AIR, a `.metallib` packs it, and pipeline creation translates it for one GPU. Compare lowered work at the same specialization and architecture:

```bash
xcrun -sdk macosx metal -mmacosx-version-min=27.0 kernels.metal -o kernels.metallib
xcrun metal-tt -gpu-family metal4 -L "$library_dir" "$pipeline_script" -o "$archive"
```

- `MTL4PipelineDataSetSerializer` records what a compiler made, as binaries for an archive or a script for `metal-tt`
- `MTL4CompilerTaskOptions.lookupArchives` lists archives to search. A pipeline an archive lacks compiles at run time without an error
- `MTLPixelFormatUnspecialized` and `MTL4BlendStateUnspecialized` leave attachments open until a second call that compiles no shader body
- `metal-objdump --section=__compute` shows translated code, and `metal-source -flatbuffers=json` the script inside an archive
- Materials records cold pipeline creation time on a Mac in `compilation.tsv`. Each tab-separated row gives the kernel name, elapsed seconds and the count of entries in `MTLFunction.functionConstantsDictionary`. Time each kernel with a fresh compiler cache and no shipped archive. Enter the forming and loss kernels separately. For layer and mixture kernels record the slowest join mode. The release recipe selects kernels above three seconds and includes every join mode for each selected kernel. The [Metal translator](https://developer.apple.com/documentation/metal/compiling-binary-archives-from-a-custom-configuration-script) targets GPU architectures for macOS, filtered to Metal 4. Chips sharing an architecture use the same translation
- Time a general stage with constants 0 and 1 true for controls and their derivatives, 2 zero to keep every member and 3 true for history. Leave spatial guides unset. Stages without field controls bind an empty list. A stage without losses or spans binds an inactive history so the general pipeline leaves the surface alone where another would read its history. When the function declares constants and none are set, use an empty specialization. A function without constants uses the library entry directly. Shading and tracing link both intersection functions
- The queue first asks the archives for the exact pipeline. During compilation a stage can also run a resident pipeline with fewer omissions or its declared general pipeline. The next dispatch takes the exact one once it arrives. Both Swift and Rhino keep the same material from their first small bake through refinement. A different linkage for spatial guides, point list or new supply count needs a matching pipeline
- To measure first use, open the release with an empty queue cache and record the time to the first small picture and the refined picture. Compare a plain fired unit, a glazed one and an edited field. Separate archive hits from compiler time and compare the next opening with the cache populated
- `MTL4CounterHeap` timestamps and commit feedback measure different intervals, and overlapping passes count in both

| [INDEX] | [CONTROL]                                      | [CONSEQUENCE]                                                                   |
| :-----: | :--------------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `-fmetal-math-mode=fast`                       | Assumes no NaN, infinity or signed zero, and may regroup and fuse               |
|  [02]   | `-fmetal-math-mode=relaxed`                    | Keeps NaN and infinity, and may still erase a compensated residual              |
|  [03]   | `-fmetal-math-mode=safe`                       | Keeps grouping. `#pragma METAL fp contract(off)` also stops fusing              |
|  [04]   | `-fmetal-math-fp32-functions=precise`          | Picks precise functions. `metal::fast::` and `metal::precise::` choose per call |
|  [05]   | `-fmetal-rtz-fp-conversion`                    | Rounds narrowing conversions toward zero                                        |
|  [06]   | `-ftexture-write-rounding-mode=native,rte,rtz` | Rounds stores to float textures after the shader's own arithmetic               |
|  [07]   | `-fpreserve-invariance`                        | Honors `[[invariant]]`, so pipelines place a vertex alike                       |

Workspace compiles read `.config/metal.cfg`, which states MSL 4.1, logging, relaxed math and precise functions, and keeps the compiler from assuming that a loop ends. [Function accuracy](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=368), [Pipeline scripts](https://developer.apple.com/documentation/metal/compiling-binary-archives-from-a-custom-configuration-script).
