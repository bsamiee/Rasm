# [PARALLEL_MEMORY]

Parallel memory throughput depends on eliminating cache-line coherence ping-pong, partitioning mutable outputs into cache-aligned bands, and isolating producer and consumer state in lock-free rings.

## [01]-[CACHE_LINES_AND_FALSE_SHARING]

Cache-line width varies by architecture (128 bytes on Apple Silicon and ARM64, 64 bytes on x86-64 with adjacent-line spatial prefetchers contesting 128-byte pairs):
- Align per-thread mutable state to `std::hardware_destructive_interference_size`, with `-mcpu` naming the target core as the constant follows it
- Pin one constant (`inline constexpr std::size_t cache_line_bytes = 128;`) in public ABI headers, where flags differ per consumer
- Group hot shared structs into per-thread write lines, one shared read-mostly line, and cold metadata

## [02]-[BANDED_PASSES]

Accumulating passes give each worker its own row of counts and merge rows once, as a shared atomic counter moves its line between cores even under `std::memory_order::relaxed`:

```cpp
auto histogram(std::span<const std::uint32_t> samples, std::size_t bins, std::size_t bands) -> ex::sender auto {
    constexpr auto line = std::hardware_destructive_interference_size / sizeof(std::uint64_t);
    const auto table = [=](auto& counts) { return std::mdspan{counts.data(), bands, bins + line}; };
    const auto cut = [=](std::size_t band) { return samples.size() * band / bands; };
    const auto tally = [=](std::size_t band, auto& counts) {
        std::ranges::for_each(samples.subspan(cut(band), cut(band + 1U) - cut(band)),
                              [=, own = table(counts)](std::uint32_t bin) { ++own[band, bin]; });
    };
    const auto merge = [=](const auto& counts) {
        const auto total = [=, all = table(counts)](std::size_t bin) {
            return std::ranges::fold_left(
                std::views::indices(bands) | std::views::transform([=](std::size_t band) { return all[band, bin]; }), 0UZ, std::plus{});
        };
        return std::views::indices(bins) | std::views::transform(total) | std::ranges::to<std::vector>();
    };
    return ex::just(std::vector<std::uint64_t>(bands * (bins + line))) | ex::bulk(ex::par, bands, tally) | ex::then(merge);
}
```

`ex` aliases `stdexec`, the caller places the pass with `ex::starts_on(pool, histogram(...))`, and one spare line per row separates neighboring bands at any base alignment.

- Parallelize at one outer level alone and cap inner BLAS or library pools (`VECLIB_MAXIMUM_THREADS=1`, `openblas_set_num_threads(1)`)
- Cut `[0, N)` into ranges through `bulk_chunked` when workers write disjoint outputs and need no band index

## [03]-[LOCK_FREE_RINGS]

`rigtorp::SPSCQueue` holds bounded wait-free single-producer single-consumer channels, and `moodycamel::ConcurrentQueue` with producer and consumer tokens holds MPMC work. Specialized rings follow these rules:
- Hold each end's position and its last sight of the opposite end on one line, and reload that sight when it reports full or empty
- Pad backing ring buffers with leading and trailing cache-line margins so adjacent heap objects never false-share with ring endpoints
- Stamp recycled ring slots with a monotonic generation counter when reconfiguring stream layouts wait-free across producer and consumer
- Order threads through release and acquire operations, as ThreadSanitizer omits `std::atomic_thread_fence`
- Assert `std::atomic_ref<T>::is_always_lock_free` and `required_alignment` before binding `std::atomic_ref<T>` to plain array elements

```cpp
struct alignas(std::hardware_destructive_interference_size) Ring_end {
    std::atomic<std::size_t> position{};
    std::size_t seen{};

    auto reserve(const Ring_end& opposite, std::size_t limit) noexcept -> std::optional<std::size_t> {
        const auto own = position.load(std::memory_order::relaxed);
        seen = own - seen == limit ? opposite.position.load(std::memory_order::acquire) : seen;
        return own - seen == limit ? std::nullopt : std::optional{own};
    }

    auto commit(std::size_t slot) noexcept -> void { position.store(slot + 1U, std::memory_order::release); }
};
```

Producers call `reserve(consumer, capacity)` and consumers `reserve(producer, 0)`, and positions count up without wrapping, so `slot % capacity` names the element and every slot holds data.
