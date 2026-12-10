# [PARALLEL_MEMORY]

Parallel memory throughput depends on eliminating cache-line coherence ping-pong, partitioning mutable outputs into cache-aligned bands, and isolating producer and consumer state in lock-free rings.

## [01]-[CACHE_LINES_AND_FALSE_SHARING]

Cache-line widths and interference distances vary by CPU, including among ARM64 cores:
- Align private per-thread state to `std::hardware_destructive_interference_size`, a compile-time recommendation for the selected target
- Keep target-dependent padding out of public ABI headers whose consumers compile with different CPU flags
- Group hot shared structs into per-thread write lines, one shared read-mostly line, and cold metadata

## [02]-[BANDED_PASSES]

Accumulating passes give each worker its own row of counts and merge rows once, as a shared atomic counter moves its line between cores even under `std::memory_order::relaxed`:

```cpp
auto histogram(std::span<const std::uint32_t> samples, std::size_t bins, std::size_t bands) -> ex::sender auto {
    constexpr auto line = std::hardware_destructive_interference_size / sizeof(std::uint64_t);
    const auto table = [=](auto& counts) { return std::mdspan{counts.data(), bands, bins + line}; };
    const auto cut = [=](std::size_t band) { return samples.size() / bands * band + std::min(samples.size() % bands, band); };
    const auto tally = [=](std::size_t band, auto& counts) {
        std::ranges::for_each(samples.subspan(cut(band), cut(band + 1U) - cut(band)),
                              [=, own = table(counts)](std::uint32_t bin) { ++own[band, bin]; });
    };
    const auto merge = [=](const auto& counts) {
        const auto total = [=, all = table(counts)](std::size_t bin) {
            return std::ranges::fold_left(
                std::views::indices(bands) | std::views::transform([=](std::size_t band) { return all[band, bin]; }), std::uint64_t{}, std::plus{});
        };
        return std::views::indices(bins) | std::views::transform(total) | std::ranges::to<std::vector>();
    };
    return ex::just() | ex::then([=] { return std::vector<std::uint64_t>(bands * (bins + line)); })
           | ex::bulk(ex::par, bands, tally) | ex::then(merge);
}
```

`ex` aliases `stdexec`. Callers prove `bands > 0`, each sample is below `bins`, and the padded table size fits before constructing the sender. The sample storage stays alive until completion. `ex::starts_on(pool.get_scheduler(), histogram(...))` places the pass, and one spare line per row separates neighboring bands at any base alignment.

- Parallelize at one outer level alone and cap inner BLAS or library pools (`VECLIB_MAXIMUM_THREADS=1`, `openblas_set_num_threads(1)`)
- Cut `[0, N)` into ranges through `bulk_chunked` when workers write disjoint outputs and need no band index

## [03]-[LOCK_FREE_RINGS]

Use `rigtorp::SPSCQueue` for bounded single-producer single-consumer channels (`try_push` and `try_emplace` return on full, the blocking forms spin). `moodycamel::ConcurrentQueue` supports MPMC work with producer and consumer tokens and preserves each producer's order, not a global FIFO order. Specialized rings follow these rules:
- Hold each end's position and its last sight of the opposite end on one line, and reload that sight when it reports full or empty
- Pad backing ring buffers with leading and trailing cache-line margins so adjacent heap objects never false-share with ring endpoints
- Tag stream-layout changes with a generation published together with the payload; do not reuse a layout still referenced by queued elements
- Publish construction with a release store and acquire before reading; release slot reuse after the consumer destroys the element
- Check `std::atomic_ref<T>::is_always_lock_free` or `is_lock_free()` when lock freedom is required
- Meet `required_alignment` for each referenced element and access it through atomic references while any exist
- Use explicit circular indices, or unsigned sequence differences with a power-of-2 capacity so slot addressing remains correct on counter wrap
