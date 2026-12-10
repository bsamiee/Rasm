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

Use `cpp:coding` for algebraic types, ranges, and error flows, `cpp:debugging` for sanitizers and leak triage, `cpp:interoperability` for C ABI allocation tests, and `cpp:metal` for GPU buffers and heaps.

## [01]-[LAYOUT]

Memory layout follows access dimensionality and cache-line utilization:

| [INDEX] | [LAYOUT] | [ACCESS_PATTERN]                                       | [TRADE_OFF]                                           |
| :-----: | :------- | :----------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | AoS      | Random point lookups reading most fields of one record | One cache-line fetch per record, wasted lanes on scan |
|  [02]   | SoA      | Linear or SIMD scans reading a strict subset of fields | Full cache-line density, per-column streams on lookup |
|  [03]   | AoSoA    | SIMD physics or geometry passes needing grouped fields | Vertical SIMD loads with single-tile spatial locality |

- Order struct fields by descending alignment and lock footprint with `static_assert(sizeof(Record) == Expected)` to eliminate hidden padding
- Derive SoA columns and their `std::span` view from the record type, so one owner keeps every column the same length
- Offset parallel SoA column bases by an odd number of cache lines or tile as AoSoA when column byte strides are large powers of 2
- Split cold metadata into a parallel dense array indexed by the same slot index only when hot passes skip the cold table completely
- Replace pointer graphs and `std::shared_ptr` entity lists with 4-byte packed generational handles indexing dense contiguous storage
- Bucket concrete types into homogeneous contiguous arrays or tagged SoA tables so inner loops run with zero virtual dispatch

```cpp
struct Slot_handle {
    static constexpr int index_bits = 20;

    std::uint32_t index : index_bits{};
    std::uint32_t generation : 32 - index_bits{};

    auto operator==(const Slot_handle&) const -> bool = default;

    constexpr auto successor(this Slot_handle self) noexcept -> Slot_handle {
        self.generation = self.generation % (~0U >> index_bits) + 1U;
        return self;
    }
};

static_assert(sizeof(Slot_handle) == sizeof(std::uint32_t));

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

template <typename Record>
class Table {
public:
    auto view() noexcept -> Columns<Record, std::span>::type {
        auto& [... columns] = columns_;
        return {columns...};
    }

    auto push(const Record& record) -> void {
        auto& [... columns] = columns_;
        const auto& [... fields] = record;
        (columns.push_back(fields), ...);
    }

    auto erase_swap(std::size_t index) noexcept -> void {
        auto& [... columns] = columns_;
        ((columns[index] = std::move(columns.back()), columns.pop_back()), ...);
    }

private:
    Columns<Record, std::vector>::type columns_;
};
```

`Slot_handle{}` is null, as generation 0 names no live slot and `successor` wraps past it. `Table<Record>` derives one column per field, so a field added to the record reaches storage, view, and both mutations.

## [02]-[CONTAINERS]

Select contiguous and open-addressing containers by capacity bound, lookup order, reference stability, and concurrency:

| [INDEX] | [WORKLOAD]                                   | [CONTAINER]                                              |
| :-----: | :------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Fixed compile-time capacity, zero heap       | `std::array<T, N>` or `std::inplace_vector<T, N>`        |
|  [02]   | Small common case spilling to heap on bursts | `boost::container::small_vector<T, N>`                   |
|  [03]   | Double-ended contiguous buffer               | `boost::container::devector<T>`                          |
|  [04]   | Read-heavy sorted map built once             | `std::flat_map<K, V>`, `std::flat_set<K>`                |
|  [05]   | Default fast open-addressing hash map        | `ankerl::unordered_dense::map<K, V>`                     |
|  [06]   | Low peak-memory stable-bucket hash map       | `ankerl::unordered_dense::segmented_map<K, V>`           |
|  [07]   | SIMD-probed flat or pointer-stable hash map  | `boost::unordered_flat_map`, `boost::unordered_node_map` |
|  [08]   | Thread-safe concurrent hash map              | `boost::concurrent_flat_map<K, V>`                       |
|  [09]   | Pointer-stable contiguous blocks under churn | `std::hive<T>`                                           |

- Build `std::flat_map` in one pass with `std::sorted_unique` keys and values, using `extract()` and `replace()` for bulk rebuilds
- Call `std::inplace_vector::try_push_back` (returning `std::optional<T&>`) for checked insertion and `unchecked_push_back` when proven in bounds
- Add `is_transparent` to a hasher deriving `ankerl::unordered_dense::hash<std::string_view>`, so `std::string` keys look up without allocating
- Scan `unordered_dense::map` entries linearly via `.values()` and transfer storage in O(1) through `std::move(map).extract()` and `.replace(...)`
- Access `boost::concurrent_flat_map` through `cvisit`, `visit`, `try_emplace_or_visit`, and `erase_if` so shard locks guard every reference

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

| [INDEX] | [LEASE]                                       | [ALLOCATOR_OR_STORAGE]                                                               |
| :-----: | :-------------------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Bounded single-call scratch                   | Stack `std::byte[N]` + `pmr::monotonic_buffer_resource(..., null_memory_resource())` |
|  [02]   | Per-frame or per-request arena                | `std::pmr::monotonic_buffer_resource` rewound via `.release()`                       |
|  [03]   | Single-thread size-class pool                 | `std::pmr::unsynchronized_pool_resource` with `pool_options`                         |
|  [04]   | Subgraph or job needing bulk O(pages) release | `mimalloc` `mi_heap_t` freed via `mi_heap_destroy`                                   |
|  [05]   | Exclusive NUMA or pre-reserved arena          | `mi_manage_os_memory_ex` + `mi_heap_new_in_arena`                                    |
|  [06]   | Innermost hot allocation loop                 | Concrete non-virtual linear arena or reused pre-sized `vector`                       |
|  [07]   | Uninitialized buffer overwritten at once      | `std::make_unique_for_overwrite<T[]>(n)`, `string::resize_and_overwrite`             |

- Declare `using allocator_type = std::pmr::polymorphic_allocator<>;` and build nested elements via `std::uninitialized_construct_using_allocator`
- Keep `std::pmr` moves inside one resource, as `polymorphic_allocator` copies across resources (`propagate_on_container_move_assignment` is `false`)
- Poison arena tails on rewind under ASan (`__asan_poison_memory_region` / `__asan_unpoison_memory_region`) so use-after-rewind trips at once
- Call `mi_heap_destroy(heap)` for O(pages) bulk release after destructors; `mi_heap_delete(heap)` adopts live blocks into the thread's main heap
- Exclude global `mimalloc` malloc override from sanitizer builds (`asan`, `tsan`) so allocator hooks never conflict with sanitizer runtimes
- Hoist scratch buffers outside loops (`clear()` keeps capacity) and shrink `thread_local` scratch above a high-water threshold
- Overwrite buffers in place only when each output depends strictly on its own index; hold one scratch copy or dependency-radius ring otherwise

```cpp
using Unique_heap = std::unique_ptr<mi_heap_t, std::constant_wrapper<mi_heap_destroy>>;

template <typename Element>
    requires(alignof(Element) <= alignof(std::max_align_t))
struct Heap_allocator {
    using value_type = Element;

    mi_heap_t* heap;

    explicit constexpr Heap_allocator(mi_heap_t* owner) noexcept
        : heap{owner} {}

    template <typename Other>
    constexpr Heap_allocator(const Heap_allocator<Other>& other) noexcept
        : heap{other.heap} {}

    auto allocate_at_least(std::size_t count) const -> std::allocation_result<Element*> {
        auto* const block = static_cast<Element*>(mi_heap_alloc_new_n(heap, count, sizeof(Element)));
        return {block, mi_usable_size(block) / sizeof(Element)};
    }

    auto allocate(std::size_t count) const -> Element* { return allocate_at_least(count).ptr; }

    static auto deallocate(Element* block, std::size_t) noexcept -> void { mi_free(block); }

    auto operator==(const Heap_allocator&) const -> bool = default;
};

class Linear_arena {
public:
    explicit constexpr Linear_arena(std::span<std::byte> storage) noexcept
        : free_{storage} {}

    auto take(std::size_t bytes, std::size_t alignment) noexcept -> std::optional<std::span<std::byte>> {
        const auto padding = -std::bit_cast<std::uintptr_t>(free_.data()) & (alignment - 1U);
        const auto used = std::saturating_add(padding, bytes);
        return used <= free_.size() ? std::optional{std::exchange(free_, free_.subspan(used)).subspan(padding, bytes)} : std::nullopt;
    }

private:
    std::span<std::byte> free_;
};
```

`mi_heap_alloc_new_n` refuses a count that overflows and runs the new handler before it fails, throwing `std::bad_alloc` from a library built as C++ and aborting from one built as C.

## [04]-[VIEWS]

Views reshape, slice, and stride buffers in place without copying data:
- Pass contiguous 1D slices as `std::span<const T>` or `std::span<T>`, using static extent (`std::span<float, 16>`) when width is fixed
- Trace pointer-and-length pairs back to their owning container in place of wrapping pointer arithmetic in ad-hoc `std::span(ptr, count)` calls
- Shape N-D views with `std::mdspan` over `std::dims<N>`, where `layout_right_padded<P>` pads rows to a multiple of `P` elements
- Slice tiles, rows, columns, and channels via `std::submdspan(view, std::full_extent, std::strided_slice{.offset = 0, .extent = n, .stride = 2})`
- Prove alignment once through `std::is_sufficiently_aligned<N>(base)`, then `std::aligned_accessor<T, N>` states it on each access
- Carry `__restrict` non-aliasing guarantees through a custom accessor policy, as `__restrict` drops across helper boundaries
- Pad hot SIMD buffers by one vector width and zero padding lanes on recycled buffers so garbage `Inf` or `NaN` values never poison reductions

```cpp
template <typename Element, std::size_t Alignment>
using Pitched_plane =
    std::mdspan<Element, std::dims<2>, std::layout_right_padded<Alignment / sizeof(Element)>, std::aligned_accessor<Element, Alignment>>;

template <std::size_t Alignment, typename Element>
auto plane_over(std::span<Element> storage, std::dims<2> shape) noexcept -> std::optional<Pitched_plane<Element, Alignment>> {
    const typename Pitched_plane<Element, Alignment>::mapping_type mapping{shape};
    return std::is_sufficiently_aligned<Alignment>(storage.data()) && mapping.required_span_size() <= storage.size()
               ? std::optional{Pitched_plane<Element, Alignment>{storage.data(), mapping}}
               : std::nullopt;
}

template <typename Element>
struct Restrict_accessor {
    using offset_policy = Restrict_accessor;
    using element_type = Element;
    using reference = Element&;
    using data_handle_type = Element* __restrict;

    constexpr auto access(data_handle_type base, std::size_t idx) const noexcept -> reference { return base[idx]; }

    constexpr auto offset(data_handle_type base, std::size_t idx) const noexcept -> Element* { return base + idx; }
};
```

## [05]-[LIFETIME_AND_WIRE]

Reinterpret bytes, manage placement storage, encode binary buffers, and compute canonical digests without strict-aliasing undefined behavior:
- Reinterpret equal-sized trivially copyable values with `std::bit_cast<Target>(source)` in place of `reinterpret_cast` or inactive `union` members
- Decode unaligned scalar wire fields by `std::bit_cast` over a byte array in host order
- Start lifetime on aligned implicit-lifetime storage (`std::is_implicit_lifetime_v<T>`) via `std::start_lifetime_as<T>` or `_array` (nonzero count)
- Manage `alignas(T) std::byte[]` storage via `std::construct_at` and `std::destroy_at`, calling `std::launder` on reused `const` or ref slots
- Reuse caller `std::span<char>` buffers for `glaze` binary BEVE codecs, enforcing nesting depth limits and checking wire lengths before allocating
- Validate and transcode bulk UTF-8, UTF-16, UTF-32, and Base64 streams through `simdutf` in place of scalar byte loops
- Compute canonical non-cryptographic digests with `xxHash` (`XXH3_64bits`, `XXH3_128bits`, `XXH128_canonicalFromHash`) and crypto ones with `blake3`
- Define `XXH_STATIC_LINKING_ONLY` before `<xxhash.h>` for a stack `XXH3_state_t`, and hash LE integers, length-prefixed slices, one NaN, and one zero

```cpp
template <typename Scalar>
constexpr auto read_le(std::span<const std::byte, sizeof(Scalar)> bytes) noexcept -> Scalar {
    constexpr auto [... index] = std::make_index_sequence<sizeof(Scalar)>{};
    return std::bit_cast<Scalar>(std::array{bytes[std::endian::native == std::endian::little ? index : sizeof(Scalar) - 1U - index]...});
}

inline constexpr Overloaded absorb{
    [](XXH3_state_t& state, std::integral auto value) static {
        const auto wire = std::endian::native == std::endian::little ? value : std::byteswap(value);
        XXH3_128bits_update(&state, &wire, sizeof(wire));
    },
    [](this const auto& self, XXH3_state_t& state, double value) {
        self(state, std::bit_cast<std::uint64_t>(std::isnan(value) ? std::numeric_limits<double>::quiet_NaN() : value + 0.0));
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

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                             | [CORRECT_FORM]                                                     |
| :-----: | :------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `reserve(size() + 1)` inside a loop                      | Exact `reserve(n)` once or `std::ranges::to<std::vector>()`        |
|  [02]   | `std::pmr::vector<std::string>` on a monotonic arena     | `std::pmr::vector<std::pmr::string>` propagating `&pool`           |
|  [03]   | `mi_heap_stl_allocator` stored per short-lived container | 8-byte non-owning `Heap_allocator` over scoped `mi_heap_t`         |
|  [04]   | Unzeroed arena tail lanes multiplied by `0.0` masks      | Zero padding lanes on advance or use masked FMA (`MaskedMulAddOr`) |
