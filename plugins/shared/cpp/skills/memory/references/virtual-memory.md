# [VIRTUAL_MEMORY]

Virtual memory mapping, page-size discipline, OS decommit advice, NUMA placement, and release microbenchmarking govern workloads with working sets from megabytes to gigabytes.

## [01]-[MMAP_AND_PAGES]

One owner holds a mapping and its length, refuses through `std::expected`, and reads its length from the file. `require` is the predicate gate of `cpp:coding`:

```cpp
inline constexpr auto unmap = [](std::span<std::byte> region) static noexcept { ::munmap(region.data(), region.size()); };
using Mapping = boost::scope::unique_resource<std::span<std::byte>, decltype(unmap)>;

auto map_file(int file) -> std::expected<Mapping, std::error_code> {
    const auto proven = [](bool holds) static { return require(holds, std::error_code{errno, std::system_category()}); };
    struct ::stat status{};
    return proven(::fstat(file, &status) == 0)
        .transform([&] {
            return std::span{static_cast<std::byte*>(::mmap(nullptr, status.st_size, PROT_READ, MAP_PRIVATE, file, 0)),
                             static_cast<std::size_t>(status.st_size)};
        })
        .and_then([&](std::span<std::byte> region) { return proven(region.data() != MAP_FAILED).transform([&] { return Mapping{region, unmap}; }); });
}
```

Match `madvise` flags and huge-page behavior to each host kernel:

| [INDEX] | [INTENT]                          | [LINUX]                                     | [MACOS]                                               |
| :-----: | :-------------------------------- | :------------------------------------------ | :---------------------------------------------------- |
|  [01]   | Linear read-ahead scan            | `MADV_SEQUENTIAL`                           | `MADV_SEQUENTIAL`                                     |
|  [02]   | Async pre-fault before read       | `MADV_WILLNEED`                             | `MADV_WILLNEED`                                       |
|  [03]   | Release physical RSS, keep VA     | `MADV_DONTNEED` (immediate zero-on-refault) | `MADV_FREE_REUSABLE`, then `MADV_FREE_REUSE` on reuse |
|  [04]   | Large TLB coverage (random table) | `MADV_HUGEPAGE` (2 MiB) or `MAP_HUGETLB`    | 16 KiB base pages (no 2 MiB superpages on arm64)      |

- Round ranges to `sysconf(_SC_PAGESIZE)`, 16 KiB on Apple silicon
- Pages stay resident on macOS after `MADV_DONTNEED`
- Reserve `MAP_HUGETLB` (`hugetlbfs`) for static pools that never call `mremap`, as `mremap` fails on `hugetlbfs` mappings
- Pair a mapping's bytes with `std::start_lifetime_as_array<const Record>` after alignment and length validation for zero-copy read-only tables
- Read files another process can truncate through `read`, as a mapped page past the new end raises `SIGBUS`

## [02]-[NUMA_PLACEMENT]

On multi-socket Linux servers, each virtual page maps onto the NUMA node of whichever thread faults it first:
- Single-thread initialization (`std::vector<float>(n, 0.0f)`, `std::make_unique<float[]>(n)`, or `MAP_POPULATE`) pins every page onto node 0
- Allocate partitioned arrays unfaulted via `std::make_unique_for_overwrite<float[]>(n)` or anonymous `mmap` without `MAP_POPULATE`
- Initialize partitioned arrays with a parallel pass matching the compute band partition so each worker faults its own pages locally
- Interleave shared read-mostly tables across nodes via `mbind(..., MPOL_INTERLEAVE, ...)` before first touch, or use `mi_heap_set_numa_affinity`

## [03]-[MEASUREMENT]

Every layout, allocator, SIMD, or virtual-memory change must prove net speedup on measured release binaries against its baseline:
- Benchmark optimized release builds (`-O2` or `-O3 -g -fno-omit-frame-pointer`), never debug or sanitizer builds
- Configure Google Benchmark `--benchmark_min_warmup_time` so CPU frequency scaling and P/E core scheduling stabilize before timing starts
- Guard benchmarks with `benchmark::DoNotOptimize(non_const_lval)` and `benchmark::ClobberMemory()`, comparing runs via Google Benchmark `compare.py`
