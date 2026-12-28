#include "preparation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <numeric>

#include "graphics/shading/primitives.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto number_of(std::uint32_t order) -> float {
    constexpr std::uint32_t sign = 1U << 31U;
    return std::bit_cast<float>((order & sign) != 0U ? order & ~sign : ~order);
}

}

// --- [EXPORTED]

auto field_distribution_range(const field_distribution* const distribution) noexcept -> packed_float2 {
    return distribution->count != 0U ? packed_float2{number_of(~distribution->below), number_of(distribution->above)} : packed_float2{0.0F, 0.0F};
}

auto field_distribution_value(const field_distribution* const distribution, const float share) noexcept -> float {
    const auto range = field_distribution_range(distribution);
    std::array<std::uint64_t, field_distribution_bins> through{};
    std::inclusive_scan(std::begin(distribution->bins), std::end(distribution->bins), through.begin(), std::plus{}, std::uint64_t{});
    const double wanted = std::clamp(static_cast<double>(share), 0.0, 1.0) * static_cast<double>(through.back());
    const auto bin = static_cast<std::size_t>(std::ranges::distance(through.begin(), std::ranges::lower_bound(through, wanted, {}, [](std::uint64_t held) { return static_cast<double>(held); })));
    const std::size_t inside = std::min(bin, through.size() - 1UZ);
    const double before = inside > 0UZ ? static_cast<double>(through[inside - 1UZ]) : 0.0;
    const double held = static_cast<double>(through[inside]) - before;
    const double place = (static_cast<double>(inside) + (held > 0.0 ? (wanted - before) / held : 0.0)) / static_cast<double>(through.size());
    return static_cast<float>(std::lerp(static_cast<double>(range.x), static_cast<double>(range.y), place));
}
