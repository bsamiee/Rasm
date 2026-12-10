#include "bench/barriers.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string_view>

#ifdef __APPLE__
#include <sys/sysctl.h>
#endif

namespace rasm::bench {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __APPLE__
auto read_sysctl_size(std::string_view name) noexcept -> std::optional<std::size_t> {
    std::array<char, 64> key{};
    if (name.size() >= key.size()) {
        return std::nullopt;
    }
    const auto copied = std::ranges::copy(name, key.begin());
    *copied.out = '\0';
    std::uint64_t value = 0U;
    std::size_t length = sizeof(value);
    return sysctlbyname(key.data(), &value, &length, nullptr, 0U) == 0 && value > 0U ? std::optional<std::size_t>{static_cast<std::size_t>(value)} : std::nullopt;
}
#endif

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto detected_cache_geometry() noexcept -> Cache_geometry {
#ifdef __APPLE__
    const std::size_t line_bytes = read_sysctl_size("hw.cachelinesize").value_or(cache_line_bytes);
    const std::size_t l3_bytes = read_sysctl_size("hw.l3cachesize").value_or(0U);
    const std::size_t perf_l2_bytes = read_sysctl_size("hw.perflevel0.l2cachesize").value_or(0U);
    const std::size_t fallback_l2_bytes = read_sysctl_size("hw.l2cachesize").value_or(0U);
    const std::size_t detected_llc = std::ranges::max({l3_bytes, perf_l2_bytes, fallback_l2_bytes, default_llc_eviction_bytes / 2U});
    const std::size_t eviction_bytes = std::ranges::max(default_llc_eviction_bytes, detected_llc * 2U);
    return Cache_geometry{
        .line_bytes = line_bytes,
        .llc_bytes = detected_llc,
        .eviction_bytes = eviction_bytes,
    };
#else
    return Cache_geometry{};
#endif
}

}
