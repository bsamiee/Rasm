---
name: memory
description: "Use when writing or reviewing memory-sensitive C++, covering data layout, containers, allocators, views, SIMD, parallel passes, and binary formats"
---

# [CPP_MEMORY]

[REFERENCES]:
- [01]-[SIMD](references/simd.md): Multi-ISA Highway kernels, latency hiding, streaming stores, and pipelined prefetching
- [02]-[PARALLEL_MEMORY](references/parallel-memory.md): Cache-line geometry, false-sharing isolation, banded passes, and lock-free rings
- [03]-[VIRTUAL_MEMORY](references/virtual-memory.md): RAII mmap wrappers, huge pages, OS madvise contracts, NUMA first-touch, and benchmarking

## [01]-[LAYOUT]

| [INDEX] | [LAYOUT] | [ACCESS_PATTERN]                                       | [TRADE_OFF]                                           |
| :-----: | :------- | :----------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | AoS      | Random point lookups reading most fields of one record | Fields share cache lines, scans load unused fields    |
|  [02]   | SoA      | Linear or SIMD scans reading a strict subset of fields | Full cache-line density, per-column streams on lookup |
|  [03]   | AoSoA    | SIMD physics or geometry passes needing grouped fields | Contiguous SIMD loads within each tile                |

- Order fields by alignment for private records and assert size and offsets where an ABI defines the layout
- Derive SoA storage and views from the same field set. Keep columns private to one owner that preserves equal lengths across insertions and erasures
- Reserve each column before appending. Publish the new row count only when every column contains the row. Roll back partially inserted fields on failure and scope borrows to intervals without structural edits because a failed insert can still move storage
- Use contiguous storage for columns exposed as spans. A packed `std::vector<bool>` cannot supply a span of `bool`
- Check cache-set conflicts at strides of `2^k`. Vary column alignment or tile as AoSoA if conflicts dominate
- Split cold metadata into a parallel dense array indexed by the same slot index only when hot passes skip the cold table completely
- Use generational handles for stable identity when entities can move. Validate the generation and occupancy before using the slot's dense index
- Swap-erase with nonthrowing move assignment, update the moved row's slot, and skip the move when erasing the last row
- Derive handle index and generation widths from capacity and reuse limits. Retire slots before generation wrap. Include owner identity when a consumer can mix handles from different tables
- Group concrete types in homogeneous arrays when traversals benefit from static dispatch

## [02]-[CONTAINERS]

Select contiguous and open-addressing containers by capacity bound, lookup order, reference stability, and concurrency:

| [INDEX] | [WORKLOAD]                                               | [CONTAINER]                                              |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Fixed compile-time capacity, zero heap                   | `std::array<T, N>` or `std::inplace_vector<T, N>`        |
|  [02]   | Small common case spilling to heap on bursts             | `boost::container::small_vector<T, N>`                   |
|  [03]   | Double-ended contiguous buffer                           | `boost::container::devector<T>`                          |
|  [04]   | Read-heavy sorted map built once                         | `std::flat_map<K, V>`, `std::flat_set<K>`                |
|  [05]   | Open-addressing hash map with dense iteration            | `ankerl::unordered_dense::map<K, V>`                     |
|  [06]   | Low peak-memory hash map, stable references on insertion | `ankerl::unordered_dense::segmented_map<K, V>`           |
|  [07]   | SIMD-probed flat or pointer-stable hash map              | `boost::unordered_flat_map`, `boost::unordered_node_map` |
|  [08]   | Thread-safe concurrent hash map                          | `boost::concurrent_flat_map<K, V>`                       |
|  [09]   | Insert/erase churn with stable references to survivors   | `std::hive<T>`                                           |

- Build `std::flat_map` from sorted unique keys and their values with `std::sorted_unique`
- Rebuild a `flat_map` with `std::move(map).extract()` and `map.replace(std::move(keys), std::move(values))`
- Keep the containers equally long and the keys sorted and unique under the map’s comparator
- `std::inplace_vector::try_push_back` returns an empty `std::optional<T&>` when full. Prove spare capacity before `unchecked_push_back`
- Enable heterogeneous hash lookup with transparent equality and a transparent hasher that hashes both key types identically
- For `std::string` keys, use `std::equal_to<>` with an `is_transparent` hasher derived from `ankerl::unordered_dense::hash<std::string_view>`
- Scan `unordered_dense::map` via `.values()`. Move storage out with `std::move(map).extract()` and rebuild the hash index with `replace`
- Use `boost::concurrent_flat_map::cvisit` for reads, `visit` for updates, and `try_emplace_or_visit` for an insert-or-update operation
- Keep borrowed entries inside the callback and avoid reentering the same map there
- Reserve once for a known final size. Reserving one extra slot per append can make vector growth quadratic

## [03]-[ALLOCATION]

| [INDEX] | [LEASE]                                   | [ALLOCATOR_OR_STORAGE]                                                               |
| :-----: | :---------------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Bounded single-call scratch               | Stack `std::byte[N]` + `pmr::monotonic_buffer_resource(..., null_memory_resource())` |
|  [02]   | Per-frame or per-request arena            | `std::pmr::monotonic_buffer_resource` reset via `.release()`                         |
|  [03]   | Single-thread size-class pool             | `std::pmr::unsynchronized_pool_resource` with `pool_options`                         |
|  [04]   | Subgraph or job needing bulk heap release | `mimalloc` `mi_heap_t` freed via `mi_heap_destroy`                                   |
|  [05]   | Exclusive NUMA or pre-reserved arena      | `mi_manage_os_memory_ex` + `mi_heap_new_in_arena`                                    |
|  [06]   | Repeated per-element scratch              | Reused pre-sized `vector` or bounded monotonic resource                              |
|  [07]   | Uninitialized buffer overwritten at once  | `std::make_unique_for_overwrite<T[]>(n)`, `string::resize_and_overwrite`             |

- Budget for every vector reallocation in a monotonic arena. Discarded buffers consume space until release
- Reuse a scratch vector with `clear()`, which keeps its capacity. Destroy arena-backed containers before `release()`
- Release oversized `thread_local` buffers after bursts
- Propagate the allocator into nested elements with allocator-aware types (`std::pmr::vector<std::pmr::string>`) or uses-allocator constructors
- Pass the destination PMR allocator when copying. Move assignment across unequal resources moves elements. Keep both resources equal when swapping container storage
- Keep the resource and its upstream alive through destruction of every container backed by them. A resource reset frees storage before the elements can use it in a destructor
- Use `__asan_poison_memory_region` on released custom arena storage and `__asan_unpoison_memory_region` on reused allocations
- Check `mi_heap_new()` before use. Destroy heap-backed objects before `mi_heap_destroy` releases their storage
- Use `mi_heap_delete` to preserve live blocks, which callers still release with `mi_free`
- Use `mi_heap_stl_allocator` for normally aligned elements. It owns its default heap and borrows a supplied `mi_heap_t*`
- Use `mi_heap_destroy_stl_allocator` to defer block deallocation to heap destruction
- `mi_heap_mallocn` returns null on count × size overflow. Check the byte count before `mi_heap_malloc_aligned` for over-aligned blocks
- Use `mi_heap_alloc_new_n` only for a caller that expects new-handler semantics. After count overflow it can return null if the handler returns
- Keep the global mimalloc override disabled when sanitizer runs need the runtime's allocation interceptors
- Transform in place when each output reads only its own input. For overlapping windows, buffer inputs through their last read

## [04]-[VIEWS]

- Pass contiguous 1D slices as `std::span<const T>` or `std::span<T>`, using static extent (`std::span<float, 16>`) when width is fixed
- Build views from owners and slice with `subspan`. Establish a valid contiguous range before forming a span from a pointer and length
- Keep owners and elements alive through the last use. Rebuild views after reallocation or element invalidation
- Refresh a span to include appended elements even when the vector kept its storage
- Shape N-D views with `std::mdspan` over `std::dims<N>`
- Convert external byte pitches to element strides only if they divide exactly by the element size. Use `layout_stride` for an external pitch and `layout_right_padded<P>` when the layout itself rounds row pitch to a multiple of `P` elements
- Check mapping preconditions before construction. Strides must be positive and permit an ordering of axes in which each next stride covers the preceding axis's stride times its extent. For a row-major plane with unit column stride, row pitch must cover its width
- For a nonempty row-major plane, the accessible extent is `(height - 1) * pitch + width`. Guard both arithmetic operations and fit the result in the mapping's index type before construction. Compare `required_span_size()` to backing storage before binding the view. An empty plane requires no elements
- Slice with `std::submdspan` using `std::full_extent` for a whole axis, an index to remove one, or `std::range_slice` for a half-open range
- In `std::extent_slice{.offset = first, .extent = count, .stride = step}`, `count` is the number of selected elements. For an empty slice, permit `first == axis_size`. For a nonempty slice, require `first < axis_size`, a positive step and `count - 1 <= (axis_size - 1 - first) / step` after validating signs
- Check the resulting stride product and mapping when downsampling an inner axis. Independently valid slices can produce a `layout_stride` mapping whose new inner stride times extent exceeds the inherited pitch. In that case, map individual selected indices into the source or use a layout that represents them
- Use `std::aligned_accessor<T, N>` after proving the base meets `std::is_sufficiently_aligned<N>(base)`
- Slice through `default_accessor` when an empty result can start one past the buffer. `aligned_accessor::offset` requires an accessible element at the offset even though the result of `submdspan` uses the default accessor. Restore alignment only after checking the resulting base of a nonempty slice
- For aligned row starts, prove the base alignment and that the row stride in bytes is a multiple of `N`
- Use `__restrict` only on kernel pointer parameters whose accessed objects satisfy the compiler's non-aliasing contract

## [05]-[LIFETIME_AND_WIRE]

Reinterpret bytes, manage placement storage, encode binary buffers, and compute canonical digests without strict-aliasing undefined behavior:
- Use `std::bit_cast<Target>(source)` for equal-sized trivially copyable values whose bits represent a valid target value
- Decode unaligned wire fields with a byte array and explicit endian conversion. Validate lengths and offsets before slicing or allocating
- Start implicit-lifetime objects in allocated, aligned, reachable storage with `std::start_lifetime_as<T>` or `std::start_lifetime_as_array<T>`
- Validate encoded representations before starting object lifetimes over those bytes
- Manage placement storage through `std::construct_at` and `std::destroy_at`, keeping the pointer returned by construction
- Use `std::launder` after nontransparent replacement only when the new object has the required type and its bytes are already reachable
- Give `glz::read_beve` and `glz::write_beve` caller-owned `std::span<char>` buffers. A successful write returns the initialized byte count
- Bound BEVE string and array allocations using `max_string_length` and `max_array_size`, and preserve its recursive depth checks
- Use `simdutf` for bulk validation and transcoding of UTF-8, UTF-16, and UTF-32 and for Base64 encoding and decoding
- Size `simdutf` outputs with its length APIs. Check the validating conversion's error before using its output count
- Hash fields in schema order using fixed-width integers with a defined byte order and length-prefixed slices. Tag variable field types
- Normalize signed zeros and NaNs only when the schema treats their representations as equivalent
- Use `XXH3_64bits` or `XXH3_128bits` for non-cryptographic digests. Use `blake3` when collision resistance is required
- Convert a digest to canonical bytes with `XXH64_canonicalFromHash` or `XXH128_canonicalFromHash`
- For streaming digests, own `XXH3_createState()` with `XXH3_freeState` and check reset and update results
- Use `XXH_STATIC_LINKING_ONLY` for stack state with the matching statically linked xxHash implementation

```cpp
template <std::unsigned_integral Scalar>
    requires(!std::same_as<std::remove_cv_t<Scalar>, bool>)
constexpr auto read_le(std::span<const std::byte, sizeof(Scalar)> bytes) noexcept -> Scalar {
    return std::ranges::fold_left(
        bytes | std::views::reverse, Scalar{}, [](Scalar held, std::byte next) static { return static_cast<Scalar>(std::uintmax_t{held} << 8U | std::to_integer<std::uintmax_t>(next)); });
}
```
