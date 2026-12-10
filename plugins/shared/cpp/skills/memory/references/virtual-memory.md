# [VIRTUAL_MEMORY]

Virtual memory mapping, page-size discipline, OS decommit advice, NUMA placement, and release microbenchmarking govern workloads with working sets from megabytes to gigabytes.

## [01]-[MMAP_AND_PAGES]

Wrap POSIX `mmap` in one RAII owner exposing `std::span<const std::byte>` and returning `std::expected` on failure, querying `sysconf(_SC_PAGESIZE)` at runtime in place of hardcoding 4096 bytes (Apple Silicon uses 16 KiB base pages):

```cpp
struct Mapped_region {
    std::byte* base = nullptr;
    std::size_t size = 0u;

    auto bytes() const noexcept [[clang::lifetimebound]] -> std::span<const std::byte> {
        return {base, size};
    }
};

struct Unmap_region {
    static auto operator()(Mapped_region region) noexcept -> void { ::munmap(region.base, region.size); }
};

using Unique_mapping = boost::scope::unique_resource<Mapped_region, Unmap_region>;

auto map_readonly_file(int fd, std::size_t byte_length) noexcept -> std::expected<Unique_mapping, std::error_code> {
    const auto open_map = [&]() noexcept -> std::expected<Unique_mapping, std::error_code> {
        void* const addr = ::mmap(nullptr, byte_length, PROT_READ, MAP_PRIVATE, fd, 0);
        return addr == MAP_FAILED
                   ? std::expected<Unique_mapping, std::error_code>{std::unexpected{std::error_code{errno, std::system_category()}}}
                   : Unique_mapping{Mapped_region{.base = static_cast<std::byte*>(addr), .size = byte_length}, Unmap_region{}};
    };
    return require(byte_length > 0u, std::make_error_code(std::errc::invalid_argument))
        .and_then(open_map)
        .transform([](Unique_mapping mapping) noexcept {
            ::madvise(mapping.get().base, mapping.get().size, MADV_SEQUENTIAL);
            return mapping;
        });
}
```

Match `madvise` flags and huge-page behavior to each host kernel:

| [INDEX] | [INTENT]                          | [LINUX]                                     | [MACOS]                                               |
| :-----: | :-------------------------------- | :------------------------------------------ | :---------------------------------------------------- |
|  [01]   | Linear read-ahead scan            | `MADV_SEQUENTIAL`                           | `MADV_SEQUENTIAL`                                     |
|  [02]   | Async pre-fault before read       | `MADV_WILLNEED`                             | `MADV_WILLNEED`                                       |
|  [03]   | Release physical RSS, keep VA     | `MADV_DONTNEED` (immediate zero-on-refault) | `MADV_FREE_REUSABLE`, then `MADV_FREE_REUSE` on reuse |
|  [04]   | Large TLB coverage (random table) | `MADV_HUGEPAGE` (2 MiB) or `MAP_HUGETLB`    | 16 KiB base pages (no 2 MiB superpages on arm64)      |

- `MADV_DONTNEED` leaves physical RSS unchanged on macOS; pair `MADV_FREE_REUSABLE` on release with `MADV_FREE_REUSE` before reading or writing again
- Reserve `MAP_HUGETLB` (`hugetlbfs`) for static pools that never call `mremap`, as `mremap` fails on `hugetlbfs` mappings
- Pair `Mapped_region::bytes()` with `std::start_lifetime_as_array<const Record>` after alignment and length validation for zero-copy read-only tables
- Validate file lengths before mapping and guard against `SIGBUS` when external processes can truncate mapped files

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
