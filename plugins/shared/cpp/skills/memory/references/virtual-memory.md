# [VIRTUAL_MEMORY]

Virtual memory mapping, page-size discipline, OS decommit advice, NUMA placement, and release microbenchmarking govern workloads with working sets from megabytes to gigabytes.

## [01]-[MMAP_AND_PAGES]

One owner holds a nonempty regular file mapping and its length, exposes read-only bytes, and returns mapping errors through `std::expected`. `require` is the predicate gate of `cpp:coding`:

```cpp
inline constexpr auto unmap = [](std::span<const std::byte> region) static noexcept {
    ::munmap(const_cast<std::byte*>(region.data()), region.size());
};
using Mapping = boost::scope::unique_resource<std::span<const std::byte>, decltype(unmap)>;

auto map_file(int file) -> std::expected<Mapping, std::error_code> {
    const auto proven = [](bool holds) static { return require(holds, std::error_code{errno, std::system_category()}); };
    struct ::stat status{};
    return proven(::fstat(file, &status) == 0)
        .and_then([&] { return require(S_ISREG(status.st_mode) && status.st_size > 0, std::make_error_code(std::errc::invalid_argument)); })
        .and_then([&] { return require(std::in_range<std::ptrdiff_t>(status.st_size), std::make_error_code(std::errc::value_too_large)); })
        .and_then([&] {
            const auto size = static_cast<std::size_t>(status.st_size);
            const auto* const base = ::mmap(nullptr, size, PROT_READ, MAP_PRIVATE, file, 0);
            return proven(base != MAP_FAILED).transform([&] { return Mapping{std::span{static_cast<const std::byte*>(base), size}, unmap}; });
        });
}
```

Match `madvise` flags and huge-page behavior to each host kernel:

| [INDEX] | [INTENT]                          | [LINUX]                           | [MACOS]                                      |
| :-----: | :-------------------------------- | :-------------------------------- | :------------------------------------------- |
|  [01]   | Linear read-ahead scan            | `MADV_SEQUENTIAL`                 | `MADV_SEQUENTIAL`                            |
|  [02]   | Advise near-future reads          | `MADV_WILLNEED`                   | `MADV_WILLNEED`                              |
|  [03]   | Discard anonymous pages           | `MADV_DONTNEED` (zero on refault) | `MADV_FREE_REUSABLE`, then `MADV_FREE_REUSE` |
|  [04]   | Large TLB coverage (random table) | `MADV_HUGEPAGE`, `MAP_HUGETLB`    | Base pages only on arm64                     |

- Align advice ranges to `sysconf(_SC_PAGESIZE)` without including pages used by other live allocations
- On macOS, `MADV_DONTNEED` advises the kernel about access, with no immediate RSS reduction guarantee
- Reinitialize reusable pages before reading and pair `MADV_FREE_REUSABLE` with `MADV_FREE_REUSE` on reuse
- `mremap` cannot expand Linux hugetlb mappings; size fixed pools before mapping and use huge-page alignment even when moving or shrinking them
- Use `std::start_lifetime_as_array<Record>` only where the C++ implementation supports mapped storage
- Validate alignment, length, native layout and value representations of trivially copyable records before exposing typed views
- Read files another process can truncate through `read`, as a mapped page past the new end raises `SIGBUS`

## [02]-[NUMA_PLACEMENT]

On Linux under the default local allocation policy, newly allocated anonymous pages prefer the node of the faulting thread:
- Single-thread initialization (`std::vector<float>(n, 0.0f)`, `std::make_unique<float[]>(n)`, `MAP_POPULATE`) concentrates allocation near one thread
- Allocate partitioned arrays without initialization via `std::make_unique_for_overwrite<float[]>(n)`
- Use anonymous `mmap` without `MAP_POPULATE` for fresh demand-paged storage
- Initialize partitioned arrays with a parallel pass matching the compute band partition while workers stay on their intended nodes
- Interleave shared read-mostly tables via `mbind(..., MPOL_INTERLEAVE, ...)` before first touch
- Set mimalloc v3 heap NUMA affinity via `mi_heap_set_numa_affinity` before obtaining pages

## [03]-[MEASUREMENT]

Use `cpp:testing` for benchmark setup and baseline comparison. Measure the memory behavior named by the change:
- Separate mapping or allocation time, page-fault and initialization cost, and steady-state traversal throughput
- Compare peak resident bytes and allocation counts alongside latency
- Record working-set size, placement, page size, and whether pages are already resident
