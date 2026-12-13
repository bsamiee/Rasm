# [PARALLEL_MEMORY]

## [01]-[CACHE_LINES_AND_FALSE_SHARING]

Cache-line widths and interference distances vary by CPU, including among ARM64 cores:
- Align private per-thread state to `std::hardware_destructive_interference_size` where available. The library reports a compile-time recommendation
- Measure spacing when one binary runs across different cache geometries
- Keep target-dependent padding out of public ABI headers whose consumers compile with different CPU flags
- Group hot shared structs into per-thread write lines, one shared read-mostly line, and cold metadata

## [02]-[BANDED_PASSES]

Give each work band a private row of counts and merge after the pass joins. A shared atomic counter still moves its cache line between cores under `std::memory_order::relaxed`.

```cpp
auto histogram(std::span<const std::uint32_t> samples, std::size_t bins, std::size_t bands) -> stdexec::sender auto {
    constexpr auto padding = (std::hardware_destructive_interference_size - 1U) / sizeof(std::uint64_t) + 1U;
    const auto stride = bins + padding;
    const auto cut = [=](std::size_t band) { return samples.size() / bands * band + std::min(samples.size() % bands, band); };
    const auto tally = [=](std::size_t band, std::vector<std::uint64_t>& counts) noexcept {
        const auto row = std::span{counts}.subspan(band * stride, bins);
        std::ranges::for_each(samples.subspan(cut(band), cut(band + 1U) - cut(band)), [row](std::uint32_t bin) { ++row[bin]; });
    };
    const auto merge = [=](std::span<const std::uint64_t> counts) {
        const auto total = [=](std::size_t bin) {
            return std::ranges::fold_left(std::views::indices(bands), std::uint64_t{}, [=](auto sum, auto band) {
                return sum + counts[band * stride + bin];
            });
        };
        return std::views::indices(bins) | std::views::transform(total) | std::ranges::to<std::vector>();
    };
    return stdexec::just() | stdexec::then([=] { return std::vector<std::uint64_t>(bands * stride); }) | stdexec::bulk(stdexec::par, bands, tally) | stdexec::then(merge);
}
```

Require `bands > 0`, samples below `bins`, and a representable stride and table size. Keep samples alive and unchanged through completion. Schedule with `stdexec::starts_on(pool.get_scheduler(), histogram(...))`.

Padding isolates writes even on an unaligned base. Folding by bin builds one result vector at the cost of strided reads across rows.

- Parallelize at one outer level alone and cap inner BLAS or library pools (`VECLIB_MAXIMUM_THREADS=1`, `openblas_set_num_threads(1)`)
- When `bulk_chunked` workers write contiguous disjoint ranges, partition in aligned cache-line units and handle partial end lines separately

## [03]-[LOCK_FREE_RINGS]

Use `rigtorp::SPSCQueue` for bounded single-producer single-consumer channels. `try_push` and `try_emplace` report a full queue immediately. The waiting forms spin. `moodycamel::ConcurrentQueue` supports token-based bulk operations for MPMC use. Ordering is local to each producer, and `try_enqueue` can fail when preallocated space is unavailable.

- Separate the producer's and consumer's frequently written state
- Cache reads of the opposite cursor locally and reload it with acquire when the cache indicates full or empty
- Isolate both ends of the backing storage from unrelated writers with alignment or padding
- Publish a stream layout's generation with its payload and retain that layout until its last queued element is consumed
- Publish constructed slots with a release store and acquire before reading
- Release the consumed slot after destroying its element and acquire that cursor before reusing the slot
- Check `std::atomic_ref<T>::is_always_lock_free` or `is_lock_free()` when lock freedom is required
- Meet `std::atomic_ref<T>::required_alignment` for each referenced element and access it through atomic references while any exist
- For wrapping unsigned counters keep `write - read` within capacity. Use a capacity of `2^k` so `sequence % capacity` survives wraparound
- With circular indices, reserve a slot or track occupancy separately to distinguish full from empty
