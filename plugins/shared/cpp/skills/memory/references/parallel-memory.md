# [PARALLEL_MEMORY]

Parallel memory throughput depends on eliminating cache-line coherence ping-pong, partitioning mutable outputs into cache-aligned bands, and isolating producer and consumer state in lock-free rings.

## [01]-[CACHE_LINES_AND_FALSE_SHARING]

Cache-line width varies by architecture (128 bytes on Apple Silicon and ARM64, 64 bytes on x86-64 with adjacent-line spatial prefetchers contesting 128-byte pairs):
- Align internal per-thread mutable structs to `alignas(std::hardware_destructive_interference_size)` in place of hardcoded `alignas(64)`
- Pin a fixed constant (`inline constexpr std::size_t cache_line_bytes = 128;`) on public ABI headers to prevent `-Winterference-size` layout drift
- Group hot shared structs into per-thread write lines, one shared read-mostly line (reads cause zero invalidations), and cold metadata
- Audit struct packing separately from false sharing: packing unrelated mutable fields tightly onto one line induces false sharing

## [02]-[BANDED_PASSES]

Accumulating parallel passes eliminate atomic contention by assigning each worker a cache-line-aligned row of scratch output and merging bands once after completion (`runner.run_bands` dispatches indices `[0, bands)` through `stdexec::bulk_chunked` or a fork-join band pool):

```cpp
auto histogram_banded(std::span<const std::uint32_t> indices, std::size_t bins, std::size_t bands, auto& runner) pre(bands > 0u) -> std::vector<std::uint64_t> {
    constexpr std::size_t line_bytes = std::hardware_destructive_interference_size;
    constexpr std::size_t line_elems = line_bytes / sizeof(std::uint64_t);
    struct alignas(line_bytes) Counter_line {
        std::array<std::uint64_t, line_elems> slots{};
    };
    const std::size_t lines_per_band = (bins + line_elems - 1u) / line_elems;
    std::vector<Counter_line> scratch(bands * lines_per_band);

    runner.run_bands(bands, [&](std::size_t band) noexcept {
        const std::size_t begin = (indices.size() * band) / bands;
        const std::size_t end = (indices.size() * (band + 1u)) / bands;
        const auto band_lines = std::span{scratch}.subspan(band * lines_per_band, lines_per_band);
        std::ranges::for_each(indices.subspan(begin, end - begin), [&](std::uint32_t bin) noexcept {
            ++band_lines[bin / line_elems].slots[bin % line_elems];
        });
    });

    return std::views::indices(bins)
           | std::views::transform([&](std::size_t bin) noexcept {
                 return std::ranges::fold_left(std::views::indices(bands), std::uint64_t{0u}, [&](std::uint64_t total, std::size_t band) noexcept {
                     return total + scratch[band * lines_per_band + bin / line_elems].slots[bin % line_elems];
                 });
             })
           | std::ranges::to<std::vector>();
}
```

- Shared atomic counters bounce cache-line ownership across cores even under `std::memory_order::relaxed`; accumulate into disjoint band rows
- Parallelize at one outer level alone and cap inner BLAS or library pools (`VECLIB_MAXIMUM_THREADS=1`, `openblas_set_num_threads(1)`)
- Partition static `[0, N)` ranges explicitly through `stdexec::bulk_chunked` or a fork-join runner instead of per-element mutex task queues

## [03]-[LOCK_FREE_RINGS]

Use `rigtorp::SPSCQueue` for bounded wait-free single-producer single-consumer channels and `moodycamel::ConcurrentQueue` (with explicit producer and consumer tokens) for MPMC workloads. When writing a specialized ring buffer:
- Place producer head and cached consumer tail on one 128-byte aligned line, and consumer tail and cached producer head on a second line
- Reload opposite atomic indices (`std::memory_order::acquire`) only when cached indices report full or empty, eliminating per-item coherence traffic
- Pad backing ring buffers with leading and trailing cache-line margins so adjacent heap objects never false-share with ring endpoints
- Stamp recycled ring slots with a monotonic generation counter when reconfiguring stream layouts wait-free across producer and consumer
- Express inter-thread ordering through release/acquire atomic operations in place of `std::atomic_thread_fence`, which ThreadSanitizer omits
- Verify `static_assert(std::atomic_ref<T>::is_always_lock_free)` and `required_alignment` before binding `std::atomic_ref<T>` to plain array elements

```cpp
struct Ring_slot {
    std::size_t index{};
    std::size_t next{};
};

struct alignas(128) Spsc_ring_cursors {
    alignas(128) std::atomic<std::size_t> head{0u};
    std::size_t cached_tail{0u};
    alignas(128) std::atomic<std::size_t> tail{0u};
    std::size_t cached_head{0u};

    auto try_reserve_write(std::size_t capacity) noexcept -> std::optional<Ring_slot> {
        const std::size_t cur = head.load(std::memory_order::relaxed);
        const std::size_t next = (cur + 1u == capacity) ? 0u : cur + 1u;
        cached_tail = (next == cached_tail) ? tail.load(std::memory_order::acquire) : cached_tail;
        return (next == cached_tail) ? std::nullopt : std::optional{Ring_slot{.index = cur, .next = next}};
    }

    auto commit_write(Ring_slot slot) noexcept -> void { head.store(slot.next, std::memory_order::release); }

    auto try_reserve_read(std::size_t capacity) noexcept -> std::optional<Ring_slot> {
        const std::size_t cur = tail.load(std::memory_order::relaxed);
        cached_head = (cur == cached_head) ? head.load(std::memory_order::acquire) : cached_head;
        const std::size_t next = (cur + 1u == capacity) ? 0u : cur + 1u;
        return (cur == cached_head) ? std::nullopt : std::optional{Ring_slot{.index = cur, .next = next}};
    }

    auto commit_read(Ring_slot slot) noexcept -> void { tail.store(slot.next, std::memory_order::release); }
};
```
