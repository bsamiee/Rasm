# [VIRTUAL_MEMORY]

## [01]-[MMAP_AND_PAGES]

Check `MAP_FAILED` before constructing a span and capture `errno` on failure. Borrow `mapping.get()` only while its mapping is owned.

```cpp
inline constexpr auto unmap = [](std::span<const std::byte> region) static noexcept {
    ::munmap(const_cast<std::byte*>(region.data()), region.size());
};

auto map_file(int file) -> std::expected<boost::scope::unique_resource<std::span<const std::byte>, decltype(unmap)>, std::error_code> {
    struct ::stat status{};
    const auto read_status = ::fstat(file, &status) == 0 ? std::expected<void, std::error_code>{} : std::unexpected{std::error_code{errno, std::system_category()}};
    return read_status
        .and_then([&] -> std::expected<std::size_t, std::error_code> {
            const auto size = status.st_size;
            const bool valid = S_ISREG(status.st_mode) && size > 0;
            const bool fits = std::in_range<std::size_t>(size) && std::in_range<std::ptrdiff_t>(size);
            return valid && fits ? std::expected<std::size_t, std::error_code>{static_cast<std::size_t>(size)}
                                 : std::unexpected{std::make_error_code(valid ? std::errc::value_too_large : std::errc::invalid_argument)};
        })
        .and_then([file](std::size_t size) {
            void* const base = ::mmap(nullptr, size, PROT_READ, MAP_PRIVATE, file, 0);
            return base == MAP_FAILED ? std::unexpected{std::error_code{errno, std::system_category()}}
                                      : decltype(map_file(file)){std::in_place, std::span{static_cast<const std::byte*>(base), size}, unmap};
        });
}
```

Match `madvise` flags and huge-page behavior to each host kernel:

| [INDEX] | [INTENT]                        | [LINUX]                           | [MACOS]                                      |
| :-----: | :------------------------------ | :-------------------------------- | :------------------------------------------- |
|  [01]   | Linear read-ahead scan          | `MADV_SEQUENTIAL`                 | `MADV_SEQUENTIAL`                            |
|  [02]   | Advise near-future reads        | `MADV_WILLNEED`                   | `MADV_WILLNEED`                              |
|  [03]   | Reclaim private anonymous pages | `MADV_DONTNEED` (zero on refault) | `MADV_FREE_REUSABLE`, then `MADV_FREE_REUSE` |

- Align advice addresses to the base page size from `sysconf(_SC_PAGESIZE)`. Limit page-discard advice to pages wholly owned by the caller
- On macOS, `MADV_DONTNEED` advises the kernel about access, with no immediate RSS reduction guarantee
- Check both reusable-page advice calls. Reinitialize reusable pages before reading, since they can retain their old contents or lose them
- Hint for Linux transparent huge pages with `MADV_HUGEPAGE`. Use `MAP_HUGETLB` when provisioning an explicit huge-page pool
- Size hugetlb mappings before use. `mremap` permits moves and shrinks at huge-page granularity and rejects growth
- Window a file at a page-aligned offset. Retain the aligned base and full mapped length for `munmap`, then expose the requested bytes as a borrowed slice. Prove the delta from the aligned offset plus the requested length fits before mapping
- Map immutable files, including files published by replacing the directory entry while readers hold the previous file. A private mapping still observes the underlying file's size. Use `pread` with short-read handling when a writer can truncate that same file
- Expose mapped bytes. Use `std::start_lifetime_as_array<Record>` only for validated native representations with established alignment, layout, byte order, and extent

## [02]-[NUMA_PLACEMENT]

On Linux under the default local allocation policy, newly allocated anonymous pages prefer the node of the faulting thread:
- Use fresh demand-paged anonymous mappings when placement matters. Single-thread initialization or `MAP_POPULATE` can allocate pages too early
- Initialize partitions on the workers that process them, with page-aligned boundaries where partitions cross nodes
- `std::make_unique_for_overwrite<float[]>(n)` avoids eager initialization, but allocator reuse can retain earlier placement
- Interleave shared read-mostly tables via `mbind(..., MPOL_INTERLEAVE, ...)` before first touch
- Set `mi_heap_set_numa_affinity` before obtaining pages from that heap

## [03]-[MEASUREMENT]

Use `code:benchmark` for benchmark setup.

- Separate mapping or allocation time, page-fault and initialization cost, and steady-state traversal throughput
- Compare peak resident bytes and allocation counts alongside latency
- Record working-set size, placement, page size, and whether pages are already resident
