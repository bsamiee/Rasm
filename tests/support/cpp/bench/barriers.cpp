#include "bench/barriers.hpp"

#include <benchmark/sysinfo.h>

#include <algorithm>
#include <cstddef>

namespace rasm::bench {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t unreported_cache_floor_bytes = std::size_t{128U} << 20U;

}

// --- [SERVICES] ------------------------------------------------------------------------

Cache_evictor::Cache_evictor(std::size_t bytes)
    : lines_((bytes + sizeof(Line) - 1U) / sizeof(Line)) {}

auto Cache_evictor::eviction_bytes() -> std::size_t {
    return std::ranges::fold_left(benchmark::CPUInfo::Get().caches, unreported_cache_floor_bytes, [](std::size_t held, const benchmark::CPUInfo::CacheInfo& cache) {
        return std::ranges::max(held, 2U * static_cast<std::size_t>(std::ranges::max(cache.size, 0)));
    });
}

}
