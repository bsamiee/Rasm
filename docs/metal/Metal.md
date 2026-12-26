# [METAL]

## [01]-[LAUNCH_CONTRACTS]

Deployment targets of macOS 27 and iOS 27 select MSL 4.1 and define `__METAL_VERSION__` as `410`. Runtime compilation sets `MTLCompileOptions.languageVersion = .version4_1`. Language mode, deployment OS, command model, and hardware features govern different decisions. MSL 4.1 generic pointers and ordered atomics work on Apple7 or later through either command model. Query `supportsFamily(.metal4)` for the Metal 4 model. [MSL compiler options](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=21), [GPU feature tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=2).

| [INDEX] | [FIRST_APPLE_FAMILY] | [CAPABILITY_THAT_CHANGES_A_SHADER_OR_SCHEDULE]                                                                                                        |
| :-----: | :------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Apple6               | SIMD votes and permutations exchange lane predicates and values                                                                                       |
|  [02]   | Apple7               | SIMD reductions, scans and cooperative matrices, mesh shading, Metal 4 argument tables and tensors                                                    |
|  [03]   | Apple8               | SIMD shift-and-fill, lossy texture compression, placement sparse buffers and textures across the family, 64-bit atomic min/max on macOS               |
|  [04]   | Apple9               | Full 64-bit atomics, intersection function buffers, address-driven and indirect acceleration-structure builds, indirect mesh draws, MetalFX denoising |
|  [05]   | Apple10              | GPU neural accelerators, sampler LOD bias and min/max reduction, cube map atomics, `vertex_value`, depth bounds, raster state in indirect commands    |
|  [06]   | Apple11              | Compute forward progress, FP32 denormals, NaN/Inf-preserving vertex interpolation, RGB formats for texture buffers without shader-write usage         |

Query `supportsBCTextureCompression`, `supports32BitFloatFiltering`, and `supportsPlacementSparse` where the feature varies by device. Derive launches from the selected pipeline’s `threadExecutionWidth`, `maxTotalThreadsPerThreadgroup`, `requiredThreadsPerThreadgroup`, and `staticThreadgroupMemoryLength`. Required geometry must agree with `[[required_threads_per_threadgroup(X,Y,Z)]]` where both specify it. `[[max_total_threads_per_threadgroup(N)]]` supplies a translation bound, taking precedence over the corresponding driver flag. [Feature table footnotes](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6), [Launch geometry](https://developer.apple.com/documentation/metal/calculating-threadgroup-and-grid-sizes).

## [02]-[ADDRESS_SPACES]

A `const device T*` gives a read-only path to buffer storage. `constant T&` refers to a separate read-only address space. Entry-point pointers declare a concrete space. In MSL 4.1 a helper taking two generic `const Partial*` parameters can merge values from `thread`, `threadgroup`, or `device` in any combination. It can return the merged value and let its caller choose storage. `constant`, `threadgroup_imageblock`, `object_data`, and `ray_data` remain explicit. An unqualified member’s `this` also becomes generic in 4.1. Write `float evaluate() const thread` for a local-only member. Inlining can resolve space from provenance. A dynamic call may distinguish spaces at execution. [Generic pointer migration](https://developer.apple.com/documentation/metal/writing-reusable-gpu-functions-with-generic-pointers), [Address spaces](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=118).

Pointers into `thread`, `threadgroup` and `device` storage convert implicitly to generic pointers. `static_cast<device T*>(p)` needs device provenance. `addrspace_cast<device T*>(p)` returns null on a mismatch. `new (storage) device Record{…}` starts an object’s lifetime in aligned caller-provided storage. The placement overloads in `<metal_common>` cover `thread`, `threadgroup`, and `device`. Designate one constructor for a shared object and publish it at the relevant barrier. Allocating `new`, `delete`, RTTI, inheritance, virtual dispatch, and exceptions fall outside MSL’s restricted C++17 grammar. [Pointer casts](https://developer.apple.com/documentation/metal/writing-reusable-gpu-functions-with-generic-pointers), [Placement new](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=200), [Language restrictions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=13).

Separate `device` buffer arguments to a qualified graphics or compute function designate disjoint ranges. Derive in-place views from one bound argument and order conflicting accesses. MSL 3.1 global bindings and the Apple silicon 3.2 extension to dynamic libraries and separately compiled functions have distinct aliasing rules. API records use fixed-width fields. Reserve `size_t` and `ptrdiff_t` for internal arithmetic. `metal::uniform<T>` from `<metal_uniform>` promises draw- or dispatch-wide equality for eligible values. A result shared by one SIMD group cannot make that promise. [Stage arguments](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=134), [Global bindings](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=197), [Uniform types](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=57).

`[[buffer(N)]]`, `[[texture(N)]]`, and `[[sampler(N)]]` use independent slot namespaces. `[[id(N)]]` indexes an argument-buffer member and `[[threadgroup(N)]]` selects host-sized scratch. `[[attribute(N)]]` consumes decoded vertex-descriptor input through `[[stage_in]]`. With vertex pulling, `[[vertex_id]]` or `[[instance_id]]` derives an address and the load follows MSL layout. `[[position]]` gives clip coordinates at vertex output and raster coordinates at fragment input. `[[early_fragment_tests]]` excludes shader-produced depth or stencil. `[[depth(any)]]` places no conservative depth restriction on a returned value. [Stage attributes](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=135), [Fragment outputs](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=151).

## [03]-[SEPARABLE_STENCIL]

All kernels use `<metal_stdlib>`. The coefficients of `(1+z)⁴` are `1,4,6,4,1`. For an odd sequence of length `N`, its origin is `N/2`, tap `i` reads `i−N/2`, and the normalizer is `Σwᵢ`. One sequence determines all three. The fold accumulates in FP32 and converts once to the shader’s write type. Choose a math mode that preserves grouping when the numerical contract requires it. Use an odd nonempty sequence with nonzero gain and weights and sums representable in the working type.

```metal
#include <metal_stdlib>

template <class Read, uint N, uint... I>
static inline float4 convolve(Read read, thread const uint (&weights)[N],
                              metal::integer_sequence<uint, I...>) {
    return (... + (float(weights[I]) * read(int(I) - int(N / 2)))) /
           (float(weights[I]) + ...);
}

template <class T, int X, int Y>
[[kernel, user_annotation("binomial")]] void blur(
    metal::texture2d<T, metal::access::read> source [[texture(0)]],
    metal::texture2d<T, metal::access::write> target [[texture(1)]],
    uint2 p [[thread_position_in_grid]]) {
    constexpr uint weights[] = {1, 4, 6, 4, 1};
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto read = [&](int tap) { return float4(source.read(edge, int2(p), int2(X, Y) * tap)); };
    target.write(metal::vec<T, 4>(convolve(read, weights,
        metal::make_integer_sequence<uint, sizeof(weights) / sizeof(weights[0])>{})), p);
}

template [[host_name("blur_x_half")]] [[kernel]] void blur<half, 1, 0>(
    metal::texture2d<half, metal::access::read>, metal::texture2d<half, metal::access::write>, uint2);
template [[host_name("blur_y_half")]] [[kernel]] void blur<half, 0, 1>(
    metal::texture2d<half, metal::access::read>, metal::texture2d<half, metal::access::write>, uint2);
```

`T` selects the component type the shader reads and writes. The bound pixel format determines storage and conversion. The static step selects the axis independently. Dispatch over the exact extent with equally sized disjoint textures and signed-representable coordinates plus offsets. MSL 4.1 `read(sampler, int2, int2, uint)` clamps texel coordinates after adding the offset. Supply a valid mip level, array slice and face where applicable. A reader of a linear buffer can capture `[pixels = input, p, stride, extent]`, clamp signed coordinates before indexing, and load a `const device` element. The arithmetic retains its signature. `block_read<2,1>` and `block_read<1,2>` load adjacent texels into `block_color` on eligible views. Sparse variants also carry residency. Reads and texture atomics take an offset in `-8...7` per component on 2D, 2D array, 3D and 2D depth views, so a splat updates its neighbors from one coordinate. Add wider displacements to the signed coordinate before calling `read`. Atomics on cubes and cube arrays start at Apple10, where a kernel can accumulate a radiance probe in place. [Integer-coordinate reads](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=251), [Block dimensions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=243).

The unary left fold `(... + e)` associates from the first term and `(e + ...)` from the last. `(float4(0) + ... + e)` supplies an empty identity. The synchronous closure captures the source and position by reference with `[&]`. An init-capture copies its initializer. Returning a closure that captures coordinates and device pointer by value preserves those values while the allocation remains leased to the work. A generic lambda `[read, center](auto i) { return read(center + i); }` can recenter either reader. `[=, &scratch]` captures values and preserves an explicit borrow whose lifetime follows scratch. [MSL grammar](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=12).

Functions marked `[[vertex]]`, `[[fragment]]`, `[[kernel]]`, `[[visible]]`, or `[[stitchable]]` can be templates. Explicit instantiation emits the concrete shader under its unique `[[host_name]]`. `template <>` supplies a replacement implementation for specific arguments. The host requests `blur_x_half` as the symbol. `[[user_annotation]]` takes a nonempty string, survives instantiation unless replaced, and appears on `MTLFunctionReflection.userAnnotation`. [Qualified templates and exports](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=132).

A two-pass radius-`R` filter evaluates `2(2R+1)` taps per output and transfers the narrowed intermediate. A fused `W×H` tile covers a source footprint of `(W+2R)×(H+2R)` and can keep its `W×(H+2R)` horizontal results in FP32 scratch. That allocation and its barriers buy reuse across rows. A rolling tile cuts scratch but lengthens each group’s schedule. A direct two-dimensional pass does more arithmetic and can exploit the texture cache when support is short. Intermediate format, tap accumulation, and texture-store rounding each affect reproducibility.

## [04]-[REPRESENTATION_AND_RESIDENCY]

Culling can stream 16-byte `float4` spheres in a structure of arrays, then hand indices to geometry that gathers richer records. Striding through full instance records increases the working set of the bounds pass. AoSoA can place active fields in lane-dense blocks when classification and gathering both need metadata. Compute traffic from field sizes, lane stride and reuse. [Apple shader performance](https://developer.apple.com/videos/play/tech-talks/111373/).

| [INDEX] | [BOUNDARY]                  | [REPRESENTATION_CONSEQUENCE]                                                                                                                                                                             |
| :-----: | :-------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Shared fields               | `float3` is 16 bytes with alignment 16, `packed_float3` is 12 with alignment 4, and `float3x3` occupies 48 bytes in aligned columns. Convert packed storage to a working vector on load                  |
|  [02]   | Host records                | Agree on offsets, alignment, widths and array stride. Import a shared C declaration in Swift to preserve tail padding. Texture handle and pixel format have separate ABIs                                |
|  [03]   | Vertex fetch                | Format, offset, stride and step rate describe decoding. A decoded varying can be wider or more aligned than its source field                                                                             |
|  [04]   | Argument buffer             | Populate an MSL resource record with `MTLArgumentEncoder` or supported Tier 2 addresses and resource IDs. Include the allocations reached through the record                                             |
|  [05]   | Signed 10-bit vectors       | `pack_float_to_snorm10a2` holds a unit normal and a two-bit tangent sign in one `uint`. `unpack_snorm10a2_to_float` restores both without a bias or a rescale                                            |
|  [06]   | Metal 4 `MTL4ArgumentTable` | `setAddress(_:index:)` binds a buffer address and `setTexture(_:index:)` binds a texture ID. A slot can address an argument buffer. Dispatch or draw snapshots bindings while resource bytes remain live |

[MSL storage layout](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=24), [Argument buffers](https://developer.apple.com/documentation/metal/improving-cpu-performance-by-using-argument-buffers), [Metal 4 argument tables](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api).

Retain each owner and its staging or placement slice through the final dependent access. Call `MTLResidencySet.commit()` and attach it at queue or command-buffer scope, including allocations reached through indirect records. GPU consumers can use an ordered pending result. Before a CPU read, even of a single count, require successful producer feedback and CPU visibility. A failed producer invalidates dependent results. `MTL4CommandAllocator` storage is leased until completion independently of the reusable `MTL4CommandBuffer`. Drawables additionally follow presentation lifetime. [Recording and residency](https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api), [Residency sets](https://developer.apple.com/documentation/metal/simplifying-gpu-resource-management-with-residency-sets).

Track hazards by underlying allocation, byte range or subresource, stage, and access. Overlapping readers can run together. Other overlaps require a dependency, including the last read before reclaiming backing storage for a different view. Use device visibility for dependent device accesses and resource-alias visibility for the documented virtual-address aliasing case. Private storage can use staging transfers. CPU-visible shared ranges still require ordered reuse, and managed resources have CPU modification and GPU synchronization operations. A memoryless attachment lives in tile memory for one pass and cannot use `.load` or `.store`. Resolve a memoryless multisample target into a separate persistent texture when later passes need the result. [Memoryless storage](https://developer.apple.com/documentation/metal/mtlstoragemode/memoryless).

Before Apple10’s universal texture compression, `shaderWrite`, `pixelFormatView` or `unknown` usage can rule out lossless compression. A render target needs no `shaderWrite` flag for attachment writes. Buffer-backed views and block-compressed formats have separate constraints. After CPU uploads, an optimization blit can recover a GPU-friendly layout. [Texture optimization](https://developer.apple.com/documentation/metal/optimizing-texture-data), [Resource synchronization](https://developer.apple.com/documentation/metal/resource-synchronization), [Storage modes](https://developer.apple.com/documentation/metal/choosing-a-resource-storage-mode-for-apple-gpus).

| [INDEX] | [SCOPE]                     | [EXECUTION_AND_VISIBILITY]                                                                                                                        |
| :-----: | :-------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------ |
|  [01]   | SIMD group                  | Permutations exchange registers. `simdgroup_barrier` can also order selected memory                                                               |
|  [02]   | Threadgroup                 | `threadgroup_barrier` orders the relevant `mem_flags`. MSL 4.1 adds memory order and thread scope while retaining the same executing participants |
|  [03]   | Same Metal 4 compute pass   | A dispatch-to-dispatch encoder barrier can publish a device-written range to the next dispatch                                                    |
|  [04]   | Passes on one Metal 4 queue | Fence update and wait or producer/consumer queue barrier, with appropriate stages and visibility                                                  |
|  [05]   | Queues                      | `MTLEvent` for eligible same-device work and `MTLSharedEvent` for supported CPU, cross-device, or process timelines                               |

[Within-pass barriers](https://developer.apple.com/documentation/metal/synchronizing-stages-within-a-pass), [Producer barriers](https://developer.apple.com/documentation/metal/synchronizing-passes-with-producer-barriers), [Pass fences](https://developer.apple.com/documentation/metal/synchronizing-passes-with-a-fence), [Shader barriers](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=215).

## [05]-[STABLE_COMPACTION]

`dispatchThreads` supplies an exact grid on devices with nonuniform threadgroups. `dispatchThreadgroups` supplies full groups and allows identity padding. `[[threads_per_threadgroup]]` and `[[simdgroups_per_threadgroup]]` report actual geometry. Their `dispatch_` forms report nominal geometry and give fixed strides at edges. `[[threads_per_simdgroup]]` replaces `[[thread_execution_width]]` and reports width. `[[thread_index_in_simdgroup]]` is a physical lane index. A prefix of unit contributions numbers active invocations densely. `metal::simd_sum(1u)` counts active lanes. A `simd_shuffle` source must participate. That includes XOR partners in `simd_shuffle_xor`. `simd_broadcast_first` chooses the first active lane. Every thread in the threadgroup must reach each dynamic threadgroup barrier. Host-sized dynamic scratch takes a byte length in multiples of 16. [Compute geometry](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=157), [SIMD collectives](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=217), [Dynamic threadgroup memory](https://developer.apple.com/documentation/metal/mtlcomputecommandencoder/setthreadgroupmemorylength%28_%3Aindex%3A%29).

A packet owns up to 32 consecutive spheres. Bit `i` records visibility of its `i`th sphere. One invocation writes each packet’s mask and inclusive population within its SIMD group. Launch one SIMD group per rank threadgroup. Assign logical packets by active-lane rank inside that group, so the numbering agrees with the scan even on a partial group. The grid coordinate alone supplies no such proof. A unit plane normal and nonnegative finite radii make signed-distance comparison a conservative cull in real arithmetic.

```metal
[[kernel]] void rank_packets(const device float4* spheres [[buffer(0)]],
    device uint2* packets [[buffer(1)]], constant float4& plane [[buffer(2)]],
    constant uint& count [[buffer(3)]], uint group [[threadgroup_position_in_grid]],
    uint width [[threads_per_simdgroup]]) {
    const uint p = group * width + metal::simd_prefix_exclusive_sum(1u);
    const uint first = p * 32u;
    const uint end = first + metal::min(32u, count - first);
    uint bits = 0;
    for (uint i = first; i < end; ++i) {
        const float4 s = spheres[i];
        bits |= uint(metal::dot(plane.xyz, s.xyz) + plane.w >= -s.w) << (i - first);
    }
    packets[p] = uint2(bits, metal::simd_prefix_inclusive_sum(metal::popcount(bits)));
}

[[kernel]] void scan_packet_groups(const device uint2* packets [[buffer(0)]],
    device uint* group_base [[buffer(1)]], constant uint& packet_count [[buffer(2)]],
    constant uint& rank_width [[buffer(3)]]) {
    const uint g = metal::simd_prefix_exclusive_sum(1u);
    const uint terminal = metal::min((g + 1u) * rank_width, packet_count) - 1u;
    group_base[g] = metal::simd_prefix_exclusive_sum(packets[terminal].y);
}

[[kernel]] void scatter_packets(const device uint2* packets [[buffer(0)]],
    const device uint* group_base [[buffer(1)]], device uint* indices [[buffer(2)]],
    uint p [[thread_position_in_grid]], uint group [[threadgroup_position_in_grid]]) {
    const uint2 packet = packets[p];
    const uint end = group_base[group] + packet.y;
    for (uint remaining = packet.x; remaining != 0; remaining &= remaining - 1u) {
        indices[end - metal::popcount(remaining)] = p * 32u + metal::ctz(remaining);
    }
}
```

Let `W` be the rank pipeline's SIMD width, `P = ⌈count/32⌉` and `G = ⌈P/W⌉`, computed in wide host arithmetic. Launch exactly `P` invocations for rank and scatter with nominal group size `W` in both pipelines. Scatter uses that partition only for addressing and can have a different SIMD width. The last packet reads only valid spheres. `scan_packet_groups` reads each group’s terminal prefix, including a ragged final group. It launches exactly `G` invocations within a single SIMD group of its own pipeline. Beyond that width, scan contiguous tiles of summaries, recursively scan tile totals and add the bases back in a later dispatch. Each packet owns the interval ending at `group_base[g] + inclusive`. Clearing the lowest bit removes the smallest remaining index. A `popcount` per survivor derives the next destination from the remaining mask. A separate incrementing cursor trades that population count for another live induction variable. For packet `p=2` with mask `0b10110` and exclusive end `10`, remaining counts `3, 2, 1` place source indices `65, 66, 68` into `7, 8, 9`. Empty packets write nothing. The total is `group_base[G−1] + packets[P−1].y`. A `uint` count through `UINT_MAX` bounds it. Reserve `count` slots or size the output from the completed scan. Empty input launches no packet work and produces total zero.

With packets rooted at byte offset `b`, rank writes `[b,b+8P)`. The summary dispatch reads the second word of each terminal packet, and scatter reads the whole range. Between rank and summary in a Metal 4 compute pass, encode `encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)`. Order each scan level and scatter after its writer with the corresponding visibility. Submission order allows overlap. Retain packet and base owners and their residency until scatter completes. Keep the indices through the last consumer, including indirect geometry readers. [Metal 4 same-pass synchronization](https://developer.apple.com/documentation/metal/synchronizing-stages-within-a-pass).

The schedule stores and reloads eight bytes per packet and loads an extra word per SIMD group for the summary, plus scan traffic. It trades coalescing in an AoS sphere stream and serial work within each packet for compact global ranks and zero threadgroup scratch. A position-major AoSoA stripe of `W` packets places equal bit positions at adjacent addresses while preserving logical order. A one-sphere-per-lane variant exports inclusive counts per sphere for better load balance at higher rank traffic. `simd_ballot` preserves lane positions, `simd_prefix_exclusive_sum` ranks active contributions, and `simd_is_first` elects an active lane. A SIMD reservation through a relaxed atomic can remove the global scan when output order may follow scheduling. [SIMD votes and scans](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=217).

## [06]-[PERSISTENT_WORK]

A grid-stride loop partitions static work. A persistent grid amortizes launch work over irregular tasks and needs a schedule for exhaustion and recycling. One schedule leases a slab per generation, maps the producer’s grid bijectively to its slots, and dispatches consumers after a device-visible barrier. Consumers receive addresses into that slab and read complete records. Return the slab after every consumer finishes. A shared-event signal ordered after their last access can mark that point. Independent producers need separate timelines because a higher signal satisfies every lower wait. The next producer overwrites every slot before any new reader runs. The slab lease identifies the generation and the ordered schedule removes per-slot flags. An indirect consumer also needs its produced dispatch arguments published before the command reads them. [Same-pass ordering](https://developer.apple.com/documentation/metal/synchronizing-stages-within-a-pass), [Metal shared events](https://developer.apple.com/documentation/metal/mtlsharedevent).

When readers overlap a producer, publish each ready slot separately. A relaxed `atomic_fetch_add_explicit` can issue unique reservations within a lease. Threads of different threadgroups then exchange records through `coherent(device)` storage and a release-acquire pair naming its `mem_flags`:

```metal
[[kernel]] void exchange(coherent(device) device metal::atomic_uint* epochs [[buffer(0)]],
    coherent(device) device uint* slots [[buffer(1)]], device uint* observed [[buffer(2)]],
    constant uint& generation [[buffer(3)]], uint index [[thread_position_in_grid]],
    uint count [[threads_per_grid]]) {
    const uint peer = count - 1U - index;
    slots[index] = index;
    metal::atomic_store_explicit(&epochs[index], generation, metal::memory_order_release, metal::mem_flags::mem_device);
    observed[index] = metal::atomic_load_explicit(&epochs[peer], metal::memory_order_acquire, metal::mem_flags::mem_device) == generation
        ? slots[peer] : ~0U;
}
```

Only an observation of the published generation authorizes the dependent payload read, and `?:` keeps that read behind it. `metal::select` consumes evaluated values, so its speculative load would race. An unpublished slot returns `~0U`. Initialize epochs to a value distinct from the generation. Retire all readers before overwriting a slot and clear stale epochs before a generation repeats. For a single total order across publishers, use `memory_order_seq_cst` for every participating atomic. Coherent textures use `memory_coherence_device` where supported. A read–write texture’s `fence()` orders the specified same-invocation accesses through that texture. [Coherence](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=123), [Atomic ordering](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=300).

An elected producer must be able to run while consumers wait. `[[forward_progress_usage(automatic)]]`, `weak`, and `simdgroup_parallel` govern these assumptions, and an explicit `MTLForwardProgressUsage` on the descriptor takes precedence. `[[kernel, persistent]]` and `optimizeForPersistentKernel` enable persistent tuning. The pipeline’s `recommendedPersistentThreadgroupsPerGrid(forThreadsPerThreadgroup:)` depends on launch shape. `.weak` is incompatible with persistent optimization. `#pragma METAL contention_relief` takes `default`, `automatic`, or `none` at file scope before the function, as a function body refuses it. Separately compiled functions retain their setting. Apple11’s device guarantees also matter. A resident grid size alone gives no proof for an arbitrary spin dependency. [Progress modes](https://developer.apple.com/documentation/metal/mtlforwardprogressusage), [Persistent tuning](https://developer.apple.com/documentation/metal/mtlcomputepipelinedescriptor/optimizeforpersistentkernel), [Contention relief](https://developer.apple.com/documentation/metal/mtl4computepipelinedescriptor/contentionrelief), [GPU guarantees](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6).

Bound each traversal inside the shader. A work budget limits one dispatch. Continue from the unprocessed range with the prior state until every accepted contribution is included. A ranking step that needs one winner over the entire input can stride over it in one group. With several groups, merge their candidates before applying the winner. Count that update even after the last selection.

A caller’s deadline bounds its wait. Metal has no API to cancel a committed command buffer. The system can report `.timeout` independently. Keep the submission and its resources alive after a wait expires. WebKit chose a three-second deadline to leave time before a five-second WindowServer timeout. Those figures describe the policy in that change. Reports of compute loops outliving their process make a driver timeout an unreliable termination condition. [Timeout code](https://developer.apple.com/documentation/metal/mtl4commandqueueerror-swift.struct/code/timeout), [WebKit command deadline](https://github.com/WebKit/WebKit/commit/70e3ec2467), [Endless compute shaders on macOS](https://github.com/WebKit/WebKit/commit/2a34f2731a), [Kernel outliving its process](https://github.com/ml-explore/mlx/issues/3830), [Loop bounds in generated MSL](https://github.com/gfx-rs/wgpu/blob/a0c9d51b7b2e08407b077462542eecdcc1e4a934/naga/src/back/msl/writer.rs#L1049-L1175).

## [07]-[FRAGMENT_FOOTPRINTS]

For normalized UV mapped by `A`, screen-space steps become `A·∂UV/∂x` and `A·∂UV/∂y`. `gradient2d` carries these derivatives in normalized coordinates. The sampler converts to texel-space footprints using the texture’s dimensions. A rotation preserves lengths in normalized space yet can change texel footprints for nonsquare textures. Reusing the base texture’s texel-space footprint for a differently sized layer would misstate its mip or anisotropy. Compute derivatives in uniform control flow. Pass explicit gradients to samples taken after divergence.

```metal
constant uint layer_count [[function_constant(0)]];
struct SurfaceUV { float2 uv [[center_perspective]]; };

[[fragment]] half4 coat(SurfaceUV surface [[stage_in]],
    metal::texture2d<half> base [[texture(0)]], metal::sampler filter [[sampler(0)]],
    metal::texture2d_array<half> layers [[texture(1), function_constant(layer_count)]],
    constant metal::float2x2& mapping [[buffer(0)]]) {
    const float2 uv = mapping * surface.uv;
    const metal::gradient2d footprint(mapping * metal::dfdx(surface.uv),
                                      mapping * metal::dfdy(surface.uv));
    auto color = float4(base.sample(filter, uv, footprint));
    for (uint i = 0; i < layer_count; ++i) {
        const auto over = float4(layers.sample(filter, uv, i, footprint));
        color = over + (1.0f - over.a) * color;
    }
    return half4(color);
}
```

Supply index 0 as `MTLDataType.uint` through `MTLFunctionConstantValues`, or package those values in `MTL4SpecializedFunctionDescriptor`. `function_constant(layer_count)` keeps the binding for any nonzero value, with no derived `bool` to initialize at program scope. For `0` the specialized signature lacks texture 1 and its loop has no iterations. For `L>0` bind the array in slot 1 with at least `L` slices and resident backing storage. Reflection reports concrete bindings. Key the pipeline by export, constants, linked code, vertex and render descriptors, sample count, and device. The layers hold premultiplied linear color in back-to-front order. Each layer represents the affine operator `x ↦ c + t·x` with `t = 1−α`. Composing front `(a,u)` with back `(b,v)` gives `(a+u·b, u·v)`. This associative product permits an ordered tree reduction in exact arithmetic. Reversing layers can change RGB. Combined alpha remains `1 − (1 − α_front)(1 − α_back)` in exact arithmetic. A different tree changes rounding. `coord::normalized` fixes UV units. A `clamp_to_zero` border changes a stencil's effective gain where `clamp_to_edge` would repeat a sample. `access::sample` enables eligible filtering, `level(lod)` fixes the mip, `gather` returns a component across the filter neighborhood, and `sample_compare` filters comparisons. Apple10 `lodBias` and min/max `reductionMode` apply to supported sampling setups. Nearest or unmipmapped configurations can bypass reduction. [Function constants](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=190), [Apple specialization example](https://developer.apple.com/documentation/metal/using-function-specialization-to-build-pipeline-variants), [Sampling](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=237), [Reduction constraints](https://developer.apple.com/documentation/metal/mtlsamplerdescriptor/reductionmode).

`[[stitchable]]` implies `[[visible]]` and emits graph metadata. This exposure curve uses one input adaptation in two consumers. Use finite nonnegative scene-linear RGB and a positive exposure factor. The luminance coefficients assume linear Rec. 709 primaries.

```metal
[[stitchable]] float4 expose(float3 rgb, float exposure) {
    const float3 exposed = exposure * rgb;
    return float4(exposed, metal::dot(exposed, float3(0.2126f, 0.7152f, 0.0722f)));
}
[[stitchable]] float shoulder(float4 scene) { return 1.0f / (1.0f + scene.w); }
[[stitchable]] float3 reconstruct(float4 scene, float gain) { return scene.xyz * gain; }
```

Use two `MTLFunctionStitchingInputNode`s for RGB and exposure. In an `MTLFunctionStitchingGraph`, share one `expose` node as the input to `shoulder` and the first argument to `reconstruct`, and use the shoulder result as reconstruction’s second argument. The shared node keeps luminance and RGB in the same exposure domain. A control dependency orders nodes with effects. Match the types and address spaces at each edge. A node can pass a whole record or a device pointer whose storage remains live through the call. A stitching graph fixes calls at link time. A pipeline-linked `visible_function_table<Signature>` maps a runtime material index to a callable with the matching ABI. Grouped materials can exchange divergent calls for specialized draws. Intersection tables use a distinct traversal ABI. [Function stitching](https://developer.apple.com/documentation/metal/mtlfunctionstitchinggraph), [Visible function tables](https://developer.apple.com/documentation/metal/mtlvisiblefunctiontable), [MSL dynamic linkage](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=128).

## [08]-[TILE_STATE]

`[[color(N)]]` can fetch the current attachment location. An explicit `imageblock<T, imageblock_layout::explicit>` gives a programmable per-pixel record. Implicit layout derives from attachments. `[[raster_order_group(N)]]` orders conflicting accesses at the same pixel and, for per-sample shading, sample. In bounded transparency, sorted insertion with a total depth tie rule preserves the nearest `K` fragments regardless of arrival. For increasing depth away from the camera, arrivals `0.2, 0.8, 0.4` at `K=2` retain `0.2, 0.4`. The evicted `0.8` contributes to the same far-tail estimator as a fragment rejected on arrival. For straight colors `C`, approximate the tail color by `ΣαC / Σα` when the sum is positive. Premultiply by tail coverage `1 − Π(1−α)`. A zero sum contributes transparent black. These operations are commutative in real arithmetic and lose far depth order. Start with the tail, then composite retained fragments back-to-front. Budget imageblock storage per sample and tile. Resolve loses individual sample values, and a rasterization-rate map changes logical-to-physical attachment coordinates. A separate render pass gives consumers a boundary for the completed prior fragment stage. [Imageblock transparency](https://developer.apple.com/documentation/metal/implementing-order-independent-transparency-with-image-blocks), [Rate maps](https://developer.apple.com/documentation/metal/mtlrasterizationratemap).

Give each object threadgroup one index from the compacted stream. One invocation writes `(total,1,1)` as three contiguous `uint` fields at the 4-byte-aligned indirect address, matching `MTLDispatchThreadgroupsIndirectArguments`. On Apple9, an indirect mesh draw can consume that record after its producer dependency. An `MTLIndirectCommandBuffer` can also hold GPU-generated mesh commands. On Apple10 a `render_command` also encodes cull mode, winding, fill mode, depth clip, depth bias and depth-stencil state, so two-sided surfaces and decals share one buffer with opaque draws. An `[[object]]` invocation passes a bounded `object_data` payload containing the meshlet identifier and calls `mesh_grid_properties.set_threadgroups_per_grid` to launch its mesh work. Omitting that call emits zero mesh groups. `[[mesh]]` defines the vertices, indices, primitive records and actual primitive count in `mesh<V,P,MaxV,MaxP,topology::triangle>`. Use `set_vertex`, `set_index` and `set_primitive` with distinct writers and publish the actual count through `set_primitive_count`. The maxima bound storage and work in flight. Retain the command record and the resources it reaches through execution. Legacy tessellation belongs to the Metal 3 command model. Mesh pipelines have distinct ray tracing and function-pointer restrictions. [Mesh types and bounds](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=74), [Object and mesh functions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=130), [Indirect mesh dispatch](https://developer.apple.com/documentation/metal/mtl4rendercommandencoder/drawmeshthreadgroupswithindirectbuffer%28_%3Athreadsperobjectthreadgroup%3Athreadspermeshthreadgroup%3A%29), [Mesh capabilities](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6).

Put the meshlet’s material ID in per-primitive output. `[[flat]]` transports a selected value, while `[[center_perspective]]`, `[[centroid_perspective]]`, and `[[sample_no_perspective]]` choose interpolation point and perspective correction. `[[barycentric_coord]]` and `metal::vertex_value<T>` expose explicit weights and, on Apple10, original per-vertex values. Per-view amplification supplies viewport and layer mappings. [Explicit barycentrics](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=73), [Interpolation attributes](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=176).

## [09]-[RAY_VISIBILITY]

`MTLPrimitiveAccelerationStructureDescriptor` supplies geometry. `MTLInstanceAccelerationStructureDescriptor` supplies instances with transforms, masks, flags and function routing offsets. `MTL4IndirectInstanceAccelerationStructureDescriptor` consumes GPU-written build inputs. Refit preserves topology within its contract, rebuild can change it, and compaction copies into sized storage. Embedded per-primitive records trade build and residency bytes for fewer dependent metadata reads. Triangulated relief supports visibility queries along arbitrary shadow rays. For colored bounce, trace a secondary ray and evaluate the material and incident light at its hit. Procedural bounds enclose primitives conservatively, and candidate distance stays in the original ray parameterization even when instance-space direction has a different length. [Acceleration structures](https://developer.apple.com/documentation/metal/ray-tracing-with-acceleration-structures), [Per-primitive data](https://developer.apple.com/documentation/metal/improving-ray-tracing-data-access-using-per-primitive-data).

An alpha contour linear over a triangle needs three alpha coefficients and one threshold in its 16-byte primitive record. Reconstruct the first barycentric weight from the other two. The result answers acceptance for the current candidate.

```metal
#include <metal_raytracing>

struct Coverage { packed_float3 alpha; float cutoff; };
[[intersection(triangle, metal::raytracing::triangle_data, metal::raytracing::instancing)]]
bool cover(const device Coverage* coverage [[primitive_data]], float2 uv [[barycentric_coord]]) {
    const float3 barycentric(1.0f - uv.x - uv.y, uv.x, uv.y);
    return metal::dot(float3(coverage->alpha), barycentric) >= coverage->cutoff;
}
```

Mark the triangle opaque when the whole interpolant clears the threshold under the numerical convention. A triangle whose maximum cannot reach the threshold can be omitted from this visibility structure when every consumer uses that rule. Boundary triangles require the candidate function. `intersector<instancing, triangle_data>` returns the accepted result and its tag-dependent fields. With `intersection_query<…>`, `next()` exposes a candidate and commitment updates the closest accepted state. A procedural `[[intersection(bounding_box, …)]]` can return `[[accept_intersection]]` and `[[distance]]`. Writes to a traversal `[[payload]]` in `ray_data` can survive rejection. Recover shading state from the committed result or recompute it after traversal. [Intersection inputs and outputs](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=160), [Intersection query API](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=337).

Shape and instance offsets route candidate calls through an intersection function table. With a function buffer, match `intersection_function_buffer` tags. `set_base_id` selects the ray kind and `set_geometry_multiplier` spaces the entries of each geometry, both read from their low four bits. The `user_data` tag hands every function the one pointer `intersect` received through `[[user_data_buffer]]`. Lay out a record per geometry behind it, holding textures and constants, and index it by `[[geometry_id]]`, or by `[[function_id]]` where entries share geometry. MSL 4.1 exposes the accepted function’s `function_id` and reference-form `get_function_id()` on eligible intersector results. The function identifies the acceptance program, while instance and geometry identify transform and material records. A closest-hit continuation retains ray ID, hit parameter, instance and primitive IDs, barycentrics and nonreconstructible state. Reconstruct frames for shading before generating the next ray. For any-hit visibility, discard the surface record once acceptance is known. Compact surviving continuations, then group by material where shading order is immaterial and scatter to the original ray ID. Wavefront work gains coherence at the cost of continuation traffic and dispatches, while unified traversal and shading can increase live registers. [Tagged results](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=64), [Ray traversal performance](https://developer.apple.com/videos/play/wwdc2023/10128/).

## [10]-[COOPERATIVE_TILES]

A native matrix belongs to one invocation. `simdgroup_float8x8` and `simdgroup_half8x8` distribute fragments across a SIMD group. `simdgroup_load`, `simdgroup_store`, and `simdgroup_multiply_accumulate` define memory and arithmetic over fragments without exposing lane-element assignment. TensorOps can keep larger fragments distributed within a specified cooperative scope. `convolution2d` takes four-dimensional tensors and runs only at the scope of every SIMD group in the threadgroup. Eligible cooperative epilogues apply bias or activation before the output store. The fragment’s coordinates belong to the operation. OS 27 can also pass a compatible cooperative result directly into another operation, eliminating an intervening threadgroup store, synchronization, and load. [MSL SIMD matrices](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=212), [MPP cooperative tensors](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=10), [TensorOps on OS 27](https://developer.apple.com/videos/play/wwdc2026/330/?time=735).

A running Gram matrix blends pairwise dot products over an embedding suffix into the previous matrix. Bind one `[K,M]` tensor of `M` row embeddings and one initialized `[M,M]` output. Both operand views use the innermost dimension for the same quantization blocks. The descriptor transposes the second operand logically and TensorOps applies the scales. One group owns an output tile and its entire suffix K reduction. Under its exclusive ownership, it reads the previous tile and applies `α·dot + β·previous` directly in the distributed fragment before storing that same tile.

```metal
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

[[kernel]] void gram_suffix(
    metal::tensor<device metal::metal_fp8_e4m3_format, metal::dextents<int, 2>, metal::tensor_handle,
        metal::tensor_blockwise<metal::tensor_plane_scales,
            device metal::metal_fp8_ue8m0_format, 32, 1>> rows [[buffer(0)]],
    metal::tensor<device float, metal::dextents<int, 2>> gram [[buffer(1)]],
    constant int& k0 [[buffer(2)]], constant float2& blend [[buffer(3)]],
    uint2 tile [[threadgroup_position_in_grid]]) {
    constexpr auto shape = mpp::tensor_ops::matmul2d_descriptor(16, 32,
        mpp::tensor_ops::dynamic_length_v<int>, false, true);
    const int2 origin = int2(tile) * int2(shape.n, shape.m);
    auto row_band = rows.slice(k0, origin.y);
    auto column_band = rows.slice(k0, origin.x);
    auto result = gram.slice(origin.x, origin.y);
    const mpp::tensor_ops::matmul2d<shape, metal::execution_simdgroups<4>> op;
    auto product = op.get_destination_cooperative_tensor<
        decltype(row_band), decltype(column_band), float>();
    auto previous = op.get_destination_cooperative_tensor<
        decltype(row_band), decltype(column_band), float>();
    op.run(row_band, column_band, product);
    previous.load(result);
    for (short i = 0; i < product.get_capacity(); ++i) {
        product.set(i, metal::fma(blend.x, product.get(i), blend.y * previous.get(i)));
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_device);
    product.store(result);
}
```

Shapes, strides, and slice origins are innermost-first. Let `K=160` and `M=77` with data element strides `[1,256]`. FP8 data elements are one byte. An origin `[64,16]` shifts the data view by `16·256+64 = 4160` bytes and the scale view by `16S+2` bytes, where `S` is the scale-plane byte stride reported by `get_stride_bytes<tensor_plane_scales>(1)`. The scale plane has five logical entries per row and its stride follows the data-plane configuration. Local feature `35` in local row `3` uses data byte `19·256+99 = 4963` and scale byte `19S+3`, relative to their respective plane bases. The slice has 96 features and 61 rows. Each 32-feature block keeps its scale even when one view serves the transposed operand. A physically transposed copy must repack scales for its new innermost axis. [Multiplane tensor slicing](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=100), [Tensor layout limits](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=17), [Apple quantized matmul](https://developer.apple.com/videos/play/wwdc2026/330/?time=439).

`MTLTensorExtents` carries the dimensions. Bind `MTLTensor.gpuResourceID` through `setResource(_:bufferIndex:)`. `tensor_handle` refers to an external descriptor, `tensor_offset` can carry origin offsets, and `tensor_inline` embeds its descriptor in the view. `extents` records static sizes and `dextents` accepts dynamic extents. Use `MTLTensorBufferAttachments` for buffer-backed data and scale planes and preserve both allocations’ residency and lifetime. The scale plane uses `MTLTensorPlaneTypeScales`, `MTLTensorDataTypeMetalFloat8UE8M0`, and block factors `[32,1]`. An aligned `k0` in `[0,K)` slices complete scale blocks. Block-scaled data formats are `int4b_format`, `uint4b_format`, `int2b_format`, `uint2b_format`, `metal_fp4_e2m1_format`, `metal_fp8_e4m3_format`, and `metal_fp8_e5m2_format`. The exponent-only `metal_fp8_ue8m0_format` applies to the scale plane. Operation, scope, formats and layouts jointly determine hardware acceleration. [MSL formats](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=87), [Tensor resource bindings](https://developer.apple.com/documentation/metal/running-inline-ml-operations-in-a-shader-with-metal-4).

Launch `ceil(M/32)×ceil(M/16)` groups with four full SIMD groups each and satisfy the compiled shape. For `M=77`, tile `(2,4)` begins at column 64 and row 64. It owns a `13×13` corner of the physical `32×16` tile. Dynamic slices bound the ragged edges. Cooperative `get` returns zero for an invalid slot and `set` ignores it, so the loop can cover the layout’s full capacity. `load` and `store` map valid elements to the tensor views. The device-memory barrier completes all prior reads before the group overwrites its tile. Static slices suit interiors that fit. A blocked K uses `multiply` to initialize the product and `multiply_accumulate` for later aligned segments. Apply the blend after accumulation. Parallel split-K gives each segment a partial tile and requires an ordered merge. Tile size trades operand reuse against the live product and prior fragments. [MPP tiling and accumulation](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=6), [MPP cooperative tensors](https://developer.apple.com/download/files/Metal-Performance-Primitives-Programming-Guide.pdf#page=10).

## [11]-[SPLIT_REDUCTION]

For a nonempty interval of finite logits `xᵢ` and vectors `vᵢ`, retain `m=max(xᵢ)`, `d=Σexp(xᵢ−m)`, and `n=Σexp(xᵢ−m)vᵢ`. Merging intervals takes a shared maximum `M` and multiplies each partial’s `d` and `n` by `exp(m−M)` before summing. This composition is associative in real arithmetic. Within a SIMD tile it costs a maximum collective followed by reductions of the rescaled state. Use a common finite lower bound `B` and store `(B,0,0)` for a masked or empty interval. Assume all valid logits are at least `B`, all differences from the group maximum are representable, and denominators and numerators remain finite through accumulation.

```metal
struct Partial {
    float maximum;
    float denominator;
    float4 numerator;
};

[[kernel]] void combine_splits(const device Partial* partials [[buffer(0)]],
    device float* output [[buffer(1)]], uint2 p [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]) {
    const Partial tile = partials[size_t(p.y) * grid.x + p.x];
    const float maximum = metal::simd_max(tile.maximum);
    const float scale = metal::precise::exp(tile.maximum - maximum);
    const float denominator = metal::simd_sum(scale * tile.denominator);
    const float4 value = metal::simd_sum(scale * tile.numerator) / metal::max(denominator, 1.0f);
    for (uint component = p.x; component < 4; component += grid.x) {
        output[size_t(p.y) * 4 + component] = value[component];
    }
}
```

Let `W` be the SIMD width of `combine_splits`. Use an exact `S×rows` grid and groups of shape `W×1` with `1≤S≤W`. One lane reads each split, all lanes participate in each collective, and output components are partitioned by their residue modulo `S`. This assigns one writer per scalar even with one split. In a nonempty row at least one maximum has unit weight and its partial denominator is at least one. The clamp preserves a valid denominator and maps an all-empty row to zero without evaluating a zero division. For a nonempty row, `maximum + log(denominator)` also recovers log-sum-exp. Empty-row log-sum-exp still needs its own representation. A row with no splits can be represented by supplying one identity partial. A partial’s `float4` alignment leaves a 32-byte buffer stride. For scalar illustration, maxima `log(2)` and `0`, denominators `1` and `1`, and numerators `3` and `9` produce `(3+9/2)/(1+1/2)=5`. Averaging the separately normalized outputs gives `6`. Tree shape, library approximation, underflow and rounding affect the stored result. [SIMD reductions](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=222), [Online softmax](https://arxiv.org/abs/1805.02867), [FlashAttention](https://arxiv.org/abs/2205.14135).

For more than `W` splits, write one unnormalized `(M,d,n)` tuple per row segment and repeat the collective in a later dispatch, with barriers between levels. Normalize in the final level. In prefill, cull fully masked causal tiles, resolve masks at the boundary, and carry a rescaled numerator into the V product. The OS 27 TensorOps path can reuse a compatible cooperative QK tile as the input to the V product. Use the descriptor’s compatibility information before choosing that layout. Decode can split K/V to reclaim parallel work when query count is small, paying partial writes and reads. Fusion eliminates the full score matrix but holds more live tile state. Specialize QK depth and V width independently and preserve logical token positions across strided cache segments. [MLX Metal attention dispatch](https://github.com/ml-explore/mlx/blob/v0.33.0/mlx/backend/metal/scaled_dot_product_attention.cpp), [TensorOps attention](https://developer.apple.com/videos/play/wwdc2026/330/?time=563).

## [12]-[MODEL_EXECUTION]

`MPSMatrixMultiplication` evaluates `C=α op(A) op(B)+βC` over descriptors with byte strides. MPSGraph consumes operator graphs. An in-shader TensorOps tile can keep intermediate fragments in the producer, while `MTL4MachineLearningCommandEncoder` schedules a compiled model on the GPU timeline and lets the system select the execution engine. GPU neural accelerators sit in the shader cores of Apple10 and later, independently of the Neural Engine. [MPS matrix multiplication](https://developer.apple.com/documentation/metalperformanceshaders/mpsmatrixmultiplication), [Metal model execution](https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline), [GPU Neural Accelerators](https://developer.apple.com/videos/play/tech-talks/111432/).

`metal-package-builder` packages a Core ML model. Select its export with `MTL4LibraryFunctionDescriptor`, specialize dynamic dimensions in `MTL4MachineLearningPipelineDescriptor`, and reflect `MTLTensorBinding` for tensor index, shape, datatype and layout. Tensor usage `MTLTensorUsageMachineLearning` imposes unit innermost stride and the prescribed next-dimension alignment. Lease a placement heap sized by `intermediatesHeapSize` through `dispatchNetwork(intermediatesHeap:)` and order its consumers after `MTLStageMachineLearning`. Cache by model and specialized shapes. A learned tone mapper’s recurrent outputs are frame-to-frame dependencies after the old inference scratch becomes reusable. [Metal ML encoder](https://developer.apple.com/documentation/metal/mtl4machinelearningcommandencoder), [Tensor limits](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=17).

MetalFX upscaling and denoising consume motion, jitter, depth, exposure and history with effect-specific units and formats. A camera cut or discontinuous projection resets the designated temporal state. Denoised upscaling also reads normal, roughness, diffuse albedo and specular albedo, which behind glass or in a mirror belong to the surface seen through it. [WWDC26 Metal guide](https://developer.apple.com/wwdc26/guides/metal/), [Real-time neural rendering](https://developer.apple.com/videos/play/wwdc2026/359/).

## [13]-[LOWERING_AND_ARCHIVES]

Build the layer shader once as Metal IR, then specialize distinct pipeline descriptors for `layer_count=0` and for the supported positive counts. That specialization removes the array binding, fetches and composites from the zero-layer variant. It can also leave uniform arithmetic for a constant program. Match each shader and stage’s concrete specialization and device when comparing lowered work. `metal -c` emits AIR and `metal -S -emit-llvm` exposes IR, where a tail-looking recursive call can still allocate a stack. Recursion compiles in compute alone. Out-of-line helper calls passing or returning more than 128 bytes by value can corrupt struct fields in Apple’s GPU backend, even when LLVM flattens struct arguments into scalar or vector parameters; pass large aggregates by `const thread T&`, write large results through `thread T&`, or inline the helper. `.metallib` packages the library and metadata. Pipeline creation can still link and translate for the target GPU. [Metal libraries](https://developer.apple.com/documentation/metal/metal-libraries), [MSL compiler options](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=19), [Metal 4 compilation](https://developer.apple.com/documentation/metal/using-the-metal-4-compilation-api).

```bash
xcrun -sdk macosx metal -mmacosx-version-min=27.0 kernels.metal -o kernels.metallib
xcrun metal-tt -gpu-family metal4 \
    -L "$library_dir" "$pipeline_script" -o "$archive"
```

Use `MTL4SpecializedFunctionDescriptor` for concrete constants and include static and dynamic linking descriptors in the build key. `MTL4PipelineOptions.shaderReflection` describes active bindings and ABI offsets. `MTLPixelFormatUnspecialized` and `MTL4BlendStateUnspecialized` reserve attachment fields for flexible pipeline specialization. `MTL4PipelineDataSetSerializer` can capture descriptors, binaries, or both and emit a pipeline script for `metal-tt`. Supply compatible `MTL4Archive` objects through `MTL4CompilerTaskOptions.lookupArchives`. Coverage depends on the precise pipeline descriptors, constants, linked code and target. `metal-source -flatbuffers=json` can extract scripts or IR from compatible archives. `metal-lipo -archs` enumerates slices. With a concrete target, `metal-tt -arch` and `metal-objdump --section=__compute` expose translated compute code. A driver `--config` shares flags and uses `<CFGDIR>` for config-relative paths. Match source and runtime compile options. [Pipeline scripting](https://developer.apple.com/documentation/metal/compiling-binary-archives-from-a-custom-configuration-script), [Serialization](https://developer.apple.com/documentation/metal/mtl4pipelinedatasetserializer), [Flexible render specialization](https://developer.apple.com/documentation/metal/mtl4compiler/newrenderpipelinestatebyspecializationwithdescriptor%3Apipeline%3Acompletionhandler%3A).

`metal-shaderconverter` and `libmetalirconverter` translate DXIL into Metal IR. The full runtime baseline combines Tier 2 argument buffers with macOS 14 or iOS 17. Preserve the translated resource ABI and record derivative mapping and NaN/Inf assumptions alongside the conversion configuration. [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/).

| [INDEX] | [CONTROL]                                        | [LOWERING_CONSEQUENCE]                                                                                                                                                                                                 |
| :-----: | :----------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `-fmetal-math-mode=fast`                         | Permits reassociation, reciprocal substitution, cross-statement contraction and assumptions excluding NaN, Inf and signed zero                                                                                         |
|  [02]   | `-fmetal-math-mode=relaxed`                      | Preserves specified NaN and Inf behavior while allowing transformations that can erase a compensated residual                                                                                                          |
|  [03]   | `-fmetal-math-mode=safe`                         | Preserves grouping against unsafe reassociation. `#pragma METAL fp contract(off)` controls contraction separately. `contract(on)` allows within-statement contraction and `contract(fast)` allows it across statements |
|  [04]   | `-fmetal-math-fp32-functions=precise`            | Independently selects precise FP32 library functions. `metal::fast::` and `metal::precise::` select eligible variants per call. Separately defined helpers retain their arithmetic settings                            |
|  [05]   | `-fmetal-rtz-fp-conversion`                      | Changes eligible MSL 4.1 narrowing conversions from nearest-even to toward-zero. The host counterpart is `MTLCompileOptions.floatingPointConversionRoundingMode`                                                       |
|  [06]   | `-ftexture-write-rounding-mode=native\|rte\|rtz` | Selects texture-store rounding for supported format and device combinations after shader arithmetic and type conversion                                                                                                |
|  [07]   | `-fpreserve-invariance` and `[[invariant]]`      | Preserve compatible vertex calculations across pipelines at the cost of restrictions on transformations                                                                                                                |
|  [08]   | `as_type<T>(value)`                              | Reinterprets compatible bits, while numerical conversion changes representation                                                                                                                                        |

[MSL arithmetic and compilation](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=15), [Function accuracy](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=368), [Compile options](https://developer.apple.com/documentation/metal/mtlcompileoptions), [Device denormals](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf#page=6).

Compare surviving calls, addressed spaces, unroll factors and conversions at the same specialization and GPU architecture. The shader cost graph and counters can distinguish active-lane loss, memory traffic, register spills, and the occupancy limit after fusion. Compare tile sizes at the same workload, accounting for the live storage each requires. `MTL4CounterHeap` timestamps and commit feedback measure distinct intervals. Resolve counters with the documented CPU or blit-stage ordering and interpret overlapping intervals together. `gpucapture` records a `.gputrace` and `gpudebug` navigates dispatches and resources. Shader line and source records come from `-gline-tables-only` and `-frecord-sources`. `metalperftrace` or Metal System Trace relates GPU work to CPU compilation and submission, separating a cold pipeline from sustained execution. [Metal tools](https://developer.apple.com/metal/tools/), [Interactive GPU debugging](https://developer.apple.com/documentation/xcode/debugging-with-interactive-command-line-tools), [Performance trace](https://developer.apple.com/videos/play/wwdc2026/388/?time=497), [Counter resolution](https://developer.apple.com/documentation/metal/mtl4commandbuffer/resolvecounterheap%28_%3Arange%3Abuffer%3Afencetowait%3Afencetoupdate%3A%29).
