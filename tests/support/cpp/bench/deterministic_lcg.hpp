#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Perturbation_3d {
    double dx{0.0};
    double dy{0.0};
    double dz{0.0};

    constexpr auto operator==(const Perturbation_3d&) const noexcept -> bool = default;
};

class Deterministic_lcg final {
public:
    static constexpr std::uint32_t default_seed = 42U;
    static constexpr std::uint32_t multiplier = 1'664'525U;
    static constexpr std::uint32_t increment = 1'013'904'223U;

    constexpr explicit Deterministic_lcg(std::uint32_t seed = default_seed) noexcept
        : state_{seed} {}

    constexpr auto state() const noexcept -> std::uint32_t { return state_; }

    constexpr auto next_u32() noexcept -> std::uint32_t {
        const std::uint64_t next = (static_cast<std::uint64_t>(state_) * multiplier) + increment;
        state_ = static_cast<std::uint32_t>(next & 0xFFFF'FFFFULL);
        return state_;
    }

    constexpr auto next_u64() noexcept -> std::uint64_t {
        const auto high = static_cast<std::uint64_t>(next_u32());
        const auto low = static_cast<std::uint64_t>(next_u32());
        return (high << 32U) | low;
    }

    constexpr auto next_unit() noexcept -> double { return static_cast<double>(next_u32()) / 4294967296.0; }

    constexpr auto next_signed_unit() noexcept -> double { return (next_unit() * 2.0) - 1.0; }

    constexpr auto next_range(double low, double high) noexcept -> double { return low + (next_unit() * (high - low)); }

    constexpr auto next_index(std::size_t bound) noexcept -> std::size_t {
        if (bound <= 1U) {
            return 0U;
        }
        if constexpr (sizeof(std::size_t) > sizeof(std::uint32_t)) {
            if (bound > std::numeric_limits<std::uint32_t>::max()) {
                return static_cast<std::size_t>(next_u64() % static_cast<std::uint64_t>(bound));
            }
        }
        return static_cast<std::size_t>(next_u32()) % bound;
    }

    constexpr auto next_perturbation(double amplitude) noexcept -> Perturbation_3d {
        const double dx = next_signed_unit() * amplitude;
        const double dy = next_signed_unit() * amplitude;
        const double dz = next_signed_unit() * amplitude;
        return Perturbation_3d{.dx = dx, .dy = dy, .dz = dz};
    }

    constexpr auto operator==(const Deterministic_lcg&) const noexcept -> bool = default;

private:
    std::uint32_t state_{default_seed};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::random_access_range Range>
    requires(std::ranges::sized_range<Range> && std::permutable<std::ranges::iterator_t<Range>> && (std::is_lvalue_reference_v<Range> || std::ranges::borrowed_range<Range>))
constexpr auto shuffle(Range&& range, Deterministic_lcg& lcg) noexcept(std::is_nothrow_swappable_v<std::ranges::range_reference_t<Range>>) -> void {
    const auto count = static_cast<std::size_t>(std::ranges::size(range));
    if (count < 2U) {
        return;
    }
    const auto begin = std::ranges::begin(std::forward<Range>(range));
    using Difference = std::ranges::range_difference_t<Range>;
    std::ranges::for_each(std::views::iota(std::size_t{1U}, count) | std::views::reverse, [&](std::size_t upper) noexcept(std::is_nothrow_swappable_v<std::ranges::range_reference_t<Range>>) {
        const std::size_t swap_index = lcg.next_index(upper + 1U);
        std::ranges::iter_swap(std::ranges::next(begin, static_cast<Difference>(upper)), std::ranges::next(begin, static_cast<Difference>(swap_index)));
    });
}

constexpr auto shuffled_indices(std::size_t count, Deterministic_lcg& lcg) -> std::vector<std::size_t> {
    std::vector<std::size_t> indices = std::views::indices(count) | std::ranges::to<std::vector>();
    shuffle(indices, lcg);
    return indices;
}

constexpr auto perturb_scalar(double value, double amplitude, Deterministic_lcg& lcg) noexcept -> double { return value + (lcg.next_signed_unit() * amplitude); }

constexpr auto perturb_coordinates(std::span<double> coordinates, double amplitude, Deterministic_lcg& lcg) noexcept -> void {
    std::ranges::for_each(coordinates, [&](double& coordinate) noexcept { coordinate += lcg.next_signed_unit() * amplitude; });
}

constexpr auto perturbed_values(std::size_t count, double amplitude, Deterministic_lcg& lcg) -> std::vector<double> {
    return std::views::indices(count) | std::views::transform([&](std::size_t) noexcept { return lcg.next_signed_unit() * amplitude; }) | std::ranges::to<std::vector>();
}

}
