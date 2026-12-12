#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <random>
#include <ranges>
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

    explicit Deterministic_lcg(std::uint32_t seed = default_seed) noexcept
        : engine_{seed} {}

    auto next_u32() noexcept -> std::uint32_t { return engine_(); }

    auto next_u64() noexcept -> std::uint64_t {
        const auto high = static_cast<std::uint64_t>(next_u32());
        const auto low = static_cast<std::uint64_t>(next_u32());
        return (high << static_cast<unsigned>(std::numeric_limits<std::uint32_t>::digits)) | low;
    }

    auto next_unit() noexcept -> double { return static_cast<double>(next_u32()) / (static_cast<double>(decltype(engine_)::max()) + 1.0); }

    auto next_signed_unit() noexcept -> double { return (next_unit() * 2.0) - 1.0; }

    auto next_index(std::size_t bound) noexcept -> std::size_t { return bound <= 1U ? 0U : static_cast<std::size_t>((bound > decltype(engine_)::max() ? next_u64() : next_u32()) % bound); }

    auto next_perturbation(double amplitude) noexcept -> Perturbation_3d {
        const double dx = next_signed_unit() * amplitude;
        const double dy = next_signed_unit() * amplitude;
        const double dz = next_signed_unit() * amplitude;
        return Perturbation_3d{.dx = dx, .dy = dy, .dz = dz};
    }

private:
    std::linear_congruential_engine<std::uint32_t, 1'664'525U, 1'013'904'223U, 0U> engine_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::random_access_range Range>
    requires(std::ranges::sized_range<Range> && std::permutable<std::ranges::iterator_t<Range>> && (std::is_lvalue_reference_v<Range> || std::ranges::borrowed_range<Range>))
auto shuffle(Range&& range, Deterministic_lcg& lcg) noexcept(std::is_nothrow_swappable_v<std::ranges::range_reference_t<Range>>) -> void {
    const auto count = static_cast<std::size_t>(std::ranges::size(range));
    const auto begin = std::ranges::begin(std::forward<Range>(range));
    std::ranges::for_each(
        std::views::iota(std::ranges::min(1UZ, count), count) | std::views::reverse, [&](std::size_t upper) noexcept(std::is_nothrow_swappable_v<std::ranges::range_reference_t<Range>>) {
            const std::size_t swap_index = lcg.next_index(upper + 1U);
            std::ranges::iter_swap(
                std::ranges::next(begin, static_cast<std::ranges::range_difference_t<Range>>(upper)), std::ranges::next(begin, static_cast<std::ranges::range_difference_t<Range>>(swap_index)));
        });
}

inline auto shuffled_indices(std::size_t count, Deterministic_lcg& lcg) -> std::vector<std::size_t> {
    std::vector<std::size_t> indices = std::views::indices(count) | std::ranges::to<std::vector>();
    shuffle(indices, lcg);
    return indices;
}

}
