---
name: memory
description: "Use when writing or reviewing memory-sensitive C++, covering data layout, containers, allocators, views, SIMD, parallel passes, and binary formats"
---

# [CPP_MEMORY]

Covers C++ data layout, cache-dense containers, scoped allocators, multi-dimensional views, object lifetime, and binary formats. `mimalloc` supplies first-class heaps and arenas, `unordered-dense` and `boost::unordered` supply flat and concurrent hash tables, `boost::container` supplies spilling small vectors, `highway` supplies multi-ISA SIMD kernels, `xxhash` supplies canonical hashing, `glaze` supplies binary codecs, `simdutf` supplies vectorized UTF transcoding, and `spscqueue` and `concurrentqueue` supply lock-free rings.

[REFERENCES]:
- [01]-[SIMD](references/simd.md): Multi-ISA Highway kernels, latency hiding, streaming stores, and pipelined prefetching
- [02]-[PARALLEL_MEMORY](references/parallel-memory.md): Cache-line geometry, false-sharing isolation, banded passes, and lock-free rings
- [03]-[VIRTUAL_MEMORY](references/virtual-memory.md): RAII mmap wrappers, huge pages, OS madvise contracts, NUMA first-touch, and benchmarking

Use `cpp:coding` for algebraic types, ranges, and errors, `cpp:debugging` for leak triage, `cpp:testing` for allocation tests and benchmarks, and `cpp:metal` for GPU buffers and heaps.

## [01]-[LAYOUT]

Memory layout follows access dimensionality and cache-line utilization:

| [INDEX] | [LAYOUT] | [ACCESS_PATTERN]                                       | [TRADE_OFF]                                           |
| :-----: | :------- | :----------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | AoS      | Random point lookups reading most fields of one record | Fields share cache lines, scans load unused fields    |
|  [02]   | SoA      | Linear or SIMD scans reading a strict subset of fields | Full cache-line density, per-column streams on lookup |
|  [03]   | AoSoA    | SIMD physics or geometry passes needing grouped fields | Contiguous SIMD loads within each tile                |

- Order fields by alignment for private records and assert size and offsets where an ABI defines the layout
- Derive SoA columns and their `std::span` view from the record type, so one owner keeps every column the same length
- Measure cache-set conflicts when column strides are powers of 2; vary column alignment or tile as AoSoA if conflicts dominate
- Split cold metadata into a parallel dense array indexed by the same slot index only when hot passes skip the cold table completely
- Use generational handles indexing dense storage when entities need stable identity but may move
- Derive handle index and generation widths from capacity and reuse limits; retire slots before generation wrap
- Group concrete types in homogeneous arrays when traversals benefit from static dispatch

```cpp
template <typename Record, template <typename> typename Column>
struct Columns {
    struct type;
    consteval {
        const auto column = [](std::meta::info field) static {
            const std::array element{type_of(field)};
            return data_member_spec(substitute(^^Column, element), {.name = identifier_of(field)});
        };
        define_aggregate(^^type, nonstatic_data_members_of(^^Record, std::meta::access_context::current()) | std::views::transform(column));
    }
};
```

`Columns<Record, std::vector>::type` owns one column per field and `Columns<Record, std::span>::type` borrows them. Reserve all columns before inserting and roll back completed insertions if a field construction fails. Swap-erase requires non-throwing moves and updates the moved entity's slot. Views expire when any column reallocates.

## [02]-[CONTAINERS]

Select contiguous and open-addressing containers by capacity bound, lookup order, reference stability, and concurrency:

| [INDEX] | [WORKLOAD]                                               | [CONTAINER]                                              |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Fixed compile-time capacity, zero heap                   | `std::array<T, N>` or `std::inplace_vector<T, N>`        |
|  [02]   | Small common case spilling to heap on bursts             | `boost::container::small_vector<T, N>`                   |
|  [03]   | Double-ended contiguous buffer                           | `boost::container::devector<T>`                          |
|  [04]   | Read-heavy sorted map built once                         | `std::flat_map<K, V>`, `std::flat_set<K>`                |
|  [05]   | Default fast open-addressing hash map                    | `ankerl::unordered_dense::map<K, V>`                     |
|  [06]   | Low peak-memory hash map, stable references on insertion | `ankerl::unordered_dense::segmented_map<K, V>`           |
|  [07]   | SIMD-probed flat or pointer-stable hash map              | `boost::unordered_flat_map`, `boost::unordered_node_map` |
|  [08]   | Thread-safe concurrent hash map                          | `boost::concurrent_flat_map<K, V>`                       |
|  [09]   | Pointer-stable contiguous blocks under churn             | `std::hive<T>`                                           |

- Build `std::flat_map` from sorted unique keys and their values with `std::sorted_unique`
- Use `extract()` and `replace()` for bulk rebuilds that preserve sorted unique keys and equal lengths
- Call `std::inplace_vector::try_push_back` (returning `std::optional<T&>`) for checked insertion and `unchecked_push_back` when proven in bounds
- Add `is_transparent` to a hasher deriving `ankerl::unordered_dense::hash<std::string_view>`, so `std::string` keys look up without allocating
- Scan `unordered_dense::map` entries via `.values()`; `std::move(map).extract()` moves out storage, and `.replace(...)` rebuilds the hash index
- Use `boost::concurrent_flat_map` visitation (`cvisit`, `visit`, `try_emplace_or_visit`, `erase_if`), without letting references escape

```cpp
struct Text_hash : ankerl::unordered_dense::hash<std::string_view> {
    using is_transparent = void;
};

using Symbol_table = ankerl::unordered_dense::map<std::string, std::uint32_t, Text_hash, std::equal_to<>>;

auto cached_slot(boost::concurrent_flat_map<std::uint64_t, std::uint32_t>& cache, std::uint64_t key, std::uint32_t slot) -> std::uint32_t {
    cache.try_emplace_or_cvisit(key, slot, [&](const auto& entry) { slot = entry.second; });
    return slot;
}
```

## [03]-[ALLOCATION]

Match allocator lifetime to data lease length in place of fragmenting one global heap across mixed lifetimes:

| [INDEX] | [LEASE]                                   | [ALLOCATOR_OR_STORAGE]                                                               |
| :-----: | :---------------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Bounded single-call scratch               | Stack `std::byte[N]` + `pmr::monotonic_buffer_resource(..., null_memory_resource())` |
|  [02]   | Per-frame or per-request arena            | `std::pmr::monotonic_buffer_resource` rewound via `.release()`                       |
|  [03]   | Single-thread size-class pool             | `std::pmr::unsynchronized_pool_resource` with `pool_options`                         |
|  [04]   | Subgraph or job needing bulk heap release | `mimalloc` `mi_heap_t` freed via `mi_heap_destroy`                                   |
|  [05]   | Exclusive NUMA or pre-reserved arena      | `mi_manage_os_memory_ex` + `mi_heap_new_in_arena`                                    |
|  [06]   | Innermost hot allocation loop             | Reused pre-sized `vector` or bounded monotonic resource                              |
|  [07]   | Uninitialized buffer overwritten at once  | `std::make_unique_for_overwrite<T[]>(n)`, `string::resize_and_overwrite`             |

- Destroy arena-backed objects before releasing their storage
- Declare `using allocator_type = std::pmr::polymorphic_allocator<>;` and build nested elements via `std::uninitialized_construct_using_allocator`
- Keep `std::pmr` move assignments inside equal resources; unequal resources move elements as `propagate_on_container_move_assignment` is `false`
- Poison arena tails on rewind under ASan (`__asan_poison_memory_region` / `__asan_unpoison_memory_region`) so use-after-rewind trips at once
- Destroy objects before `mi_heap_destroy(heap)` frees their storage; `mi_heap_delete(heap)` preserves live blocks
- Use `mi_heap_stl_allocator` for containers on a heap and mimalloc aligned allocation APIs for over-aligned allocations
- Exclude global `mimalloc` malloc override from sanitizer builds (`asan`, `tsan`) so allocator hooks never conflict with sanitizer runtimes
- Hoist scratch buffers outside loops (`clear()` keeps capacity) and shrink `thread_local` scratch above a high-water threshold
- Overwrite in place when reads finish before their source elements change; otherwise keep the required input window or a separate buffer

```cpp
using Unique_heap = std::unique_ptr<mi_heap_t, std::constant_wrapper<mi_heap_destroy>>;
```

Check `mi_heap_new()` before use. `mi_heap_stl_allocator` can own or borrow a heap; `mi_heap_destroy_stl_allocator` leaves deallocation to heap destruction.

`mi_heap_alloc_new_n` checks count overflow and calls the new handler on failure. Mimalloc built as C aborts on terminal allocation failure; C++ builds with exceptions throw `std::bad_alloc`.

## [04]-[VIEWS]

Views reshape, slice, and stride buffers in place without copying data:
- Pass contiguous 1D slices as `std::span<const T>` or `std::span<T>`, using static extent (`std::span<float, 16>`) when width is fixed
- Trace pointer-and-length pairs back to their owning container in place of wrapping pointer arithmetic in ad-hoc `std::span(ptr, count)` calls
- Shape N-D views with `std::mdspan` over `std::dims<N>`, where `layout_right_padded<P>` pads rows to a multiple of `P` elements
- Slice tiles, rows, columns, and channels via `std::submdspan(view, std::full_extent, std::strided_slice{.offset = 0, .extent = n, .stride = 2})`
- Check base alignment with `std::is_sufficiently_aligned<N>(base)` before constructing `std::aligned_accessor<T, N>` views
- Prove alignment again for offset pointers
- Use `__restrict` only on kernel pointer parameters whose accessed objects satisfy the compiler's non-aliasing contract
- Use partial vector loads and stores for tails, or allocate padded buffers and initialize every padding lane to the reduction identity

```cpp
template <typename Element, std::size_t Alignment>
using Pitched_plane =
    std::mdspan<Element, std::dims<2>, std::layout_right_padded<Alignment / sizeof(Element)>, std::aligned_accessor<Element, Alignment>>;
```

Constrain `Alignment` to a supported alignment and a multiple of `sizeof(Element)`. Validate extents and padded span size without overflow before constructing the mapping, then prove that storage contains that span. The padded layout keeps each row aligned.

## [05]-[LIFETIME_AND_WIRE]

Reinterpret bytes, manage placement storage, encode binary buffers, and compute canonical digests without strict-aliasing undefined behavior:
- Use `std::bit_cast<Target>(source)` for equal-sized trivially copyable values whose bits represent a valid target value
- Decode unaligned scalar wire fields by `std::bit_cast` over a byte array in host order
- Start lifetime in allocated, aligned, reachable storage via `std::start_lifetime_as<T>` for implicit-lifetime types
- Use `std::start_lifetime_as_array<T>` for arrays; a zero count starts no lifetime
- Manage placement storage through `std::construct_at` and `std::destroy_at`, keeping the pointer returned by construction
- Use `std::launder` only for an existing object not transparently replacing the old one
- Reuse caller `std::span<char>` buffers for `glaze` BEVE codecs; check the returned error context
- Bound BEVE string and array allocations using `max_string_length` and `max_array_size`, and preserve its recursive depth checks
- Validate and transcode bulk UTF-8, UTF-16, UTF-32, and Base64 streams through `simdutf` in place of scalar byte loops
- Compute canonical non-cryptographic digests with `xxHash` (`XXH3_64bits`, `XXH3_128bits`, `XXH128_canonicalFromHash`) and crypto ones with `blake3`
- Define `XXH_STATIC_LINKING_ONLY` before `<xxhash.h>` to use stack `XXH3_state_t` with the matching statically linked implementation
- Hash fixed-width little-endian integers, length-prefixed slices, and canonical NaN and zero encodings

```cpp
template <std::unsigned_integral Scalar>
    requires(!std::same_as<Scalar, bool> && std::has_unique_object_representations_v<Scalar>)
constexpr auto read_le(std::span<const std::byte, sizeof(Scalar)> bytes) noexcept -> Scalar {
    static_assert(std::endian::native == std::endian::little || std::endian::native == std::endian::big);
    const auto value = [&]<std::size_t... I>(std::index_sequence<I...>) {
        return std::bit_cast<Scalar>(std::array{bytes[I]...});
    }(std::make_index_sequence<sizeof(Scalar)>{});
    return std::endian::native == std::endian::little ? value : std::byteswap(value);
}

inline constexpr Overloaded absorb{
    [](XXH3_state_t& state, std::same_as<std::uint64_t> auto value) static {
        static_assert(std::endian::native == std::endian::little || std::endian::native == std::endian::big);
        const auto wire = std::endian::native == std::endian::little ? value : std::byteswap(value);
        XXH3_128bits_update(&state, &wire, sizeof(wire));
    },
    [](this const auto& self, XXH3_state_t& state, std::same_as<double> auto value) {
        static_assert(std::numeric_limits<double>::is_iec559 && sizeof(double) == sizeof(std::uint64_t));
        const auto bits = std::isnan(value) ? std::uint64_t{0x7ff8000000000000} : value == 0.0 ? std::uint64_t{} : std::bit_cast<std::uint64_t>(value);
        self(state, bits);
    },
    [](this const auto& self, XXH3_state_t& state, std::span<const std::byte> slice) {
        self(state, std::uint64_t{slice.size()});
        XXH3_128bits_update(&state, slice.data(), slice.size());
    },
};

auto canonical_digest(const auto&... parts) noexcept -> XXH128_canonical_t {
    XXH3_state_t state;
    XXH3_INITSTATE(&state);
    XXH3_128bits_reset(&state);
    (absorb(state, parts), ...);
    XXH128_canonical_t digest;
    XXH128_canonicalFromHash(&digest, XXH3_128bits_digest(&state));
    return digest;
}
```

Hash fixed-schema fields in their declared type and order; include type tags if those vary at run time.

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                             | [CORRECT_FORM]                                                        |
| :-----: | :------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `reserve(size() + 1)` inside a loop                      | Exact `reserve(n)` once or `std::ranges::to<std::vector>()`           |
|  [02]   | `std::pmr::vector<std::string>` on a monotonic arena     | `std::pmr::vector<std::pmr::string>` propagating `&pool`              |
|  [03]   | Raw heap handles stored without lifetime ownership       | Owned or borrowed `mi_heap_stl_allocator` with explicit heap lifetime |
|  [04]   | Uninitialized arena tail lanes multiplied by `0.0` masks | Partial loads, initialized padding, or masked accumulation            |
