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
- Encapsulate parallel SoA vectors in one owner enforcing equal column lengths across push and `erase_swap`, exposing a struct of `std::span` views
- Offset parallel SoA column bases by an odd number of cache lines or tile as AoSoA when column byte strides are large powers of 2
- Split cold metadata into a parallel dense array indexed by the same slot index only when hot passes skip the cold table completely
- Replace pointer graphs and `std::shared_ptr` entity lists with 4-byte packed generational handles indexing dense contiguous storage
- Bucket concrete types into homogeneous contiguous arrays or tagged SoA tables so inner loops run with zero virtual dispatch

```cpp
struct Slot_handle {
    static constexpr std::uint32_t index_bits = 20u;
    static constexpr std::uint32_t index_mask = (1u << index_bits) - 1u;
    static constexpr std::uint32_t generation_mask = (1u << (32u - index_bits)) - 1u;
    static constexpr std::uint32_t null_raw = 0xFFFF'FFFFu;

    std::uint32_t raw = null_raw;

    constexpr auto index() const noexcept -> std::uint32_t { return raw & index_mask; }
    constexpr auto generation() const noexcept -> std::uint32_t { return (raw >> index_bits) & generation_mask; }
    constexpr auto valid() const noexcept -> bool { return raw != null_raw; }

    static constexpr auto make(std::uint32_t slot, std::uint32_t gen) noexcept -> Slot_handle {
        return {.raw = ((gen & generation_mask) << index_bits) | (slot & index_mask)};
    }

    static constexpr auto next_generation(std::uint32_t gen) noexcept -> std::uint32_t {
        const auto candidate = (gen + 1u) & generation_mask;
        return (candidate == 0u || candidate == generation_mask) ? 1u : candidate;
    }
};

static_assert(sizeof(Slot_handle) == 4);

struct Particle_columns {
    std::span<float> pos_x;
    std::span<float> pos_y;
    std::span<float> inv_mass;
};

class Particle_table {
public:
    auto view() noexcept [[clang::lifetimebound]] -> Particle_columns {
        return {.pos_x = pos_x_, .pos_y = pos_y_, .inv_mass = inv_mass_};
    }

    auto erase_swap(std::size_t idx) noexcept -> void {
        const auto last = pos_x_.size() - 1u;
        pos_x_[idx] = pos_x_[last];
        pos_y_[idx] = pos_y_[last];
        inv_mass_[idx] = inv_mass_[last];
        pos_x_.pop_back();
        pos_y_.pop_back();
        inv_mass_.pop_back();
    }

private:
    std::vector<float> pos_x_{};
    std::vector<float> pos_y_{};
    std::vector<float> inv_mass_{};
};
```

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
- Declare `using is_avalanching = void;` and `using is_transparent = void;` on `unordered_dense` hashers for zero-allocation `std::string_view` lookup
- Scan `unordered_dense::map` entries linearly via `.values()` and transfer storage in O(1) through `std::move(map).extract()` and `.replace(...)`
- Access `boost::concurrent_flat_map` through `cvisit`, `visit`, `try_emplace_or_visit`, and `erase_if` so shard locks guard every reference
- Reserve destination capacity once before batch fills or collect through `std::ranges::to<std::vector>()`

```cpp
struct Transparent_text_hash {
    using is_transparent = void;
    using is_avalanching = void;

    static auto operator()(std::string_view key) noexcept -> std::uint64_t {
        return XXH3_64bits(key.data(), key.size());
    }
};

using Symbol_table = ankerl::unordered_dense::map<std::string, std::uint32_t, Transparent_text_hash, std::equal_to<>>;
using Shared_cache = boost::concurrent_flat_map<std::uint64_t, std::uint32_t>;

auto build_sorted_index(std::vector<std::uint32_t> keys, std::vector<float> weights) -> std::flat_map<std::uint32_t, float> {
    return {std::sorted_unique, std::move(keys), std::move(weights)};
}

auto cached_slot(Shared_cache& cache, std::uint64_t key, std::uint32_t fallback) -> std::uint32_t {
    std::uint32_t value = fallback;
    cache.try_emplace_or_cvisit(key, fallback, [&](const auto& entry) noexcept { value = entry.second; });
    return value;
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
- Bind containers to a scoped `mi_heap_t` via an 8-byte non-owning allocator using `allocate_at_least` (`mi_good_size`) and `mi_free_size_aligned`
- Exclude global `mimalloc` malloc override from sanitizer builds (`asan`, `tsan`) so allocator hooks never conflict with sanitizer runtimes
- Hoist scratch buffers outside loops (`clear()` keeps capacity) and shrink `thread_local` scratch above a high-water threshold
- Overwrite buffers in place only when each output depends strictly on its own index; hold one scratch copy or dependency-radius ring otherwise

```cpp
struct Mi_heap_deleter {
    static auto operator()(mi_heap_t* heap) noexcept -> void { mi_heap_destroy(heap); }
};

using Unique_mi_heap = std::unique_ptr<mi_heap_t, Mi_heap_deleter>;

template <typename Element>
struct Mi_heap_allocator {
    using value_type = Element;
    using is_always_equal = std::false_type;

    mi_heap_t* heap;

    explicit constexpr Mi_heap_allocator(mi_heap_t& owner) noexcept
        : heap{&owner} {}

    template <typename Other>
    constexpr Mi_heap_allocator(const Mi_heap_allocator<Other>& other) noexcept
        : heap{other.heap} {}

    [[gnu::cold]] [[noreturn]] static auto fail_alloc() noexcept -> std::allocation_result<Element*> { std::terminate(); }

    auto allocate_at_least(std::size_t count) const -> std::allocation_result<Element*> {
        const auto bytes = count <= std::numeric_limits<std::size_t>::max() / sizeof(Element)
                               ? std::optional{mi_good_size(count * sizeof(Element))}
                               : std::nullopt;
        void* const block = bytes ? mi_heap_malloc_aligned(heap, *bytes, alignof(Element)) : nullptr;
        return block != nullptr ? std::allocation_result<Element*>{static_cast<Element*>(block), *bytes / sizeof(Element)} : fail_alloc();
    }

    auto allocate(std::size_t count) const -> Element* { return allocate_at_least(count).ptr; }

    static auto deallocate(Element* ptr, std::size_t count) noexcept -> void {
        mi_free_size_aligned(ptr, count * sizeof(Element), alignof(Element));
    }

    template <typename Other>
    constexpr auto operator==(const Mi_heap_allocator<Other>& other) const noexcept -> bool {
        return heap == other.heap;
    }
};

class [[clang::trivial_abi]] Linear_arena {
public:
    explicit constexpr Linear_arena(std::span<std::byte> storage) noexcept
        : cursor_{storage.data()}, remaining_{storage.size()} {}

    auto take(std::size_t bytes, std::size_t alignment) noexcept -> std::optional<std::span<std::byte>> {
        void* slot = cursor_;
        std::size_t space = remaining_;
        const auto aligned = std::has_single_bit(alignment) && std::align(alignment, bytes, slot, space) != nullptr
                                 ? std::optional{static_cast<std::byte*>(slot)}
                                 : std::nullopt;
        return aligned.transform([&](std::byte* base) noexcept {
            cursor_ = base + bytes;
            remaining_ = space - bytes;
            return std::span<std::byte>{base, bytes};
        });
    }

private:
    std::byte* cursor_;
    std::size_t remaining_;
};

auto parse_frame_scratch(std::span<const std::byte> frame) -> std::size_t {
    alignas(std::max_align_t) std::array<std::byte, 4096> stack_buf{};
    std::pmr::monotonic_buffer_resource pool{stack_buf.data(), stack_buf.size(), std::pmr::null_memory_resource()};
    std::pmr::vector<std::uint32_t> offsets{&pool};
    offsets.reserve(frame.size() / 4u);
    return offsets.capacity();
}
```

Exception-enabled allocator boundaries throw `std::bad_alloc` in place of `std::terminate()`, never returning `nullptr` for `count > 0`.

## [04]-[VIEWS]

Views reshape, slice, and stride buffers in place without copying data:
- Pass contiguous 1D slices as `std::span<const T>` or `std::span<T>`, using static extent (`std::span<float, 16>`) when width is fixed
- Trace pointer-and-length pairs back to their owning container in place of wrapping pointer arithmetic in ad-hoc `std::span(ptr, count)` calls
- Shape N-D views with `std::mdspan` over `std::dims<N>`: `layout_right`, `layout_left`, `layout_right_padded<P>` aligned pitch, `layout_stride` pitch
- Slice tiles, rows, columns, and channels via `std::submdspan(view, std::full_extent, std::strided_slice{.offset = 0, .extent = n, .stride = 2})`
- Attach `std::aligned_accessor<T, N>` after checking `std::is_sufficiently_aligned<N>(base)` at entry to propagate `std::assume_aligned<N>` on access
- Carry `__restrict` non-aliasing guarantees through a custom accessor policy, as `__restrict` drops across helper boundaries
- Pad hot SIMD buffers by one vector width and zero padding lanes on recycled buffers so garbage `Inf` or `NaN` values never poison reductions

```cpp
constexpr std::size_t simd_align = 64u;
constexpr std::size_t pad_floats = simd_align / sizeof(float);

using Pitched_plane = std::mdspan<float, std::dims<2>, std::layout_right_padded<pad_floats>, std::aligned_accessor<float, simd_align>>;

auto view_aligned_plane(std::span<float> storage, std::size_t rows, std::size_t cols, std::size_t row_stride) noexcept -> std::optional<Pitched_plane> {
    using Mapping = std::layout_right_padded<pad_floats>::mapping<std::dims<2>>;
    const bool aligned = std::is_sufficiently_aligned<simd_align>(storage.data()) && (row_stride % pad_floats == 0u);
    const bool valid_shape = rows == 0u || (row_stride >= cols && rows <= storage.size() / std::max<std::size_t>(row_stride, 1u));
    return (aligned && valid_shape)
               ? std::optional{Pitched_plane{storage.data(), Mapping{std::dims<2>{rows, cols}, row_stride}}}
               : std::nullopt;
}

template <typename Element>
struct Restrict_accessor {
    using offset_policy = Restrict_accessor;
    using element_type = Element;
    using reference = Element&;
    using data_handle_type = Element* __restrict;

    constexpr auto access(data_handle_type base, std::size_t idx) const noexcept -> reference { return base[idx]; }
    constexpr auto offset(data_handle_type base, std::size_t idx) const noexcept -> data_handle_type { return base + idx; }
};
```

## [05]-[LIFETIME_AND_WIRE]

Reinterpret bytes, manage placement storage, encode binary buffers, and compute canonical digests without strict-aliasing undefined behavior:
- Reinterpret equal-sized trivially copyable values with `std::bit_cast<Target>(source)` in place of `reinterpret_cast` or inactive `union` members
- Decode unaligned scalar wire fields via `std::ranges::copy` into `std::array<std::byte, sizeof(T)>`, conditional reverse, and `std::bit_cast<T>`
- Start lifetime on aligned implicit-lifetime storage (`std::is_implicit_lifetime_v<T>`) via `std::start_lifetime_as<T>` or `_array` (nonzero count)
- Manage `alignas(T) std::byte[]` storage via `std::construct_at` and `std::destroy_at`, calling `std::launder` on reused `const` or ref slots
- Reuse caller `std::span<char>` buffers for `glaze` binary BEVE codecs, enforcing nesting depth limits and checking wire lengths before allocating
- Validate and transcode bulk UTF-8, UTF-16, UTF-32, and Base64 streams through `simdutf` in place of scalar byte loops
- Compute canonical non-cryptographic digests with `xxHash` (`XXH3_64bits`, `XXH3_128bits`, `XXH128_canonicalFromHash`) and crypto ones with `blake3`
- Define `XXH_STATIC_LINKING_ONLY` before `<xxhash.h>` for stack `alignas(64) XXH3_state_t` with LE integers, length-prefixed slices, and fixed NaN

```cpp
template <typename Scalar>
    requires(std::integral<Scalar> || std::floating_point<Scalar>)
constexpr auto read_le(std::span<const std::byte, sizeof(Scalar)> bytes) noexcept -> Scalar {
    static_assert(std::endian::native == std::endian::little || std::endian::native == std::endian::big);
    std::array<std::byte, sizeof(Scalar)> raw{};
    std::ranges::copy(bytes, raw.begin());
    if constexpr (std::endian::native == std::endian::big) {
        std::ranges::reverse(raw);
    }
    return std::bit_cast<Scalar>(raw);
}

class Canonical_digest {
public:
    Canonical_digest() noexcept {
        XXH3_INITSTATE(&state_);
        const auto reset_ok = XXH3_128bits_reset(&state_);
        contract_assert(reset_ok == XXH_OK);
    }

    template <std::integral Number>
        requires(!std::same_as<Number, bool>)
    auto integer(Number value) noexcept -> Canonical_digest& {
        Number le = value;
        if constexpr (std::endian::native == std::endian::big) {
            le = std::byteswap(value);
        }
        const auto raw = std::bit_cast<std::array<std::byte, sizeof(Number)>>(le);
        const auto ok = XXH3_128bits_update(&state_, raw.data(), raw.size());
        contract_assert(ok == XXH_OK);
        return *this;
    }

    auto bytes(std::span<const std::byte> slice) noexcept -> Canonical_digest& {
        integer(static_cast<std::uint64_t>(slice.size()));
        const auto ok = slice.empty() ? XXH_OK : XXH3_128bits_update(&state_, slice.data(), slice.size());
        contract_assert(ok == XXH_OK);
        return *this;
    }

    auto number(double value) noexcept -> Canonical_digest& {
        constexpr std::uint64_t canonical_nan = 0x7FF8'0000'0000'0000ULL;
        const auto bits = std::isnan(value) ? canonical_nan : std::bit_cast<std::uint64_t>(value == 0.0 ? 0.0 : value);
        return integer(bits);
    }

    auto finish() const noexcept -> XXH128_canonical_t {
        XXH128_canonical_t out{};
        XXH128_canonicalFromHash(&out, XXH3_128bits_digest(&state_));
        return out;
    }

private:
    alignas(64) XXH3_state_t state_{};
};
```

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                | [CORRECT_FORM]                                                     |
| :-----: | :---------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `std::vector<std::shared_ptr<Entity>>` in hot loops         | Contiguous SoA or AoSoA storage with 4-byte `Slot_handle`          |
|  [02]   | Virtual dispatch or `std::function` called per element      | Homogeneous concrete buckets or batch dispatch outside loops       |
|  [03]   | `reserve(size() + 1)` inside a loop                         | Exact `reserve(n)` once or `std::ranges::to<std::vector>()`        |
|  [04]   | `std::pmr::vector<std::string>` on a monotonic arena        | `std::pmr::vector<std::pmr::string>` propagating `&pool`           |
|  [05]   | Move-assigning `std::pmr` containers across resources       | Keep moves inside one resource or rebuild in destination           |
|  [06]   | `mi_heap_stl_allocator` stored per short-lived container    | 8-byte non-owning `Mi_heap_allocator` over scoped `mi_heap_t`      |
|  [07]   | `reinterpret_cast<Header*>(bytes.data())` or union punning  | `std::ranges::copy` + `std::bit_cast` or `start_lifetime_as`       |
|  [08]   | Unzeroed arena tail lanes multiplied by `0.0` masks         | Zero padding lanes on advance or use masked FMA (`MaskedMulAddOr`) |
|  [09]   | `alignas(64)` hardcoded for cross-thread mutable counters   | `alignas(std::hardware_destructive_interference_size)` or `128`    |
|  [10]   | `std::atomic::fetch_add` on one shared counter per element  | Cache-line-aligned per-band rows merged once after the pass        |
|  [11]   | `MADV_DONTNEED` expecting RSS release on macOS              | `MADV_FREE_REUSABLE` on release and `MADV_FREE_REUSE` before use   |
|  [12]   | Single-thread array zero-init before multi-socket NUMA work | `make_unique_for_overwrite` + parallel banded first-touch          |
