#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <random>
#include <ranges>
#include <type_traits>
#include <vector>

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Perturbation_3d {
    double dx;
    double dy;
    double dz;

    constexpr auto operator==(const Perturbation_3d&) const noexcept -> bool = default;
};

class Deterministic_lcg final {
public:
    explicit Deterministic_lcg(std::uint32_t seed) noexcept
        : engine_{seed} {}

    auto next_u32() noexcept -> std::uint32_t { return engine_(); }

    auto next_u64() noexcept -> std::uint64_t {
        const std::uint64_t high = next_u32();
        return (high << static_cast<unsigned>(std::numeric_limits<std::uint32_t>::digits)) | next_u32();
    }

    auto next_unit() noexcept -> double { return static_cast<double>(next_u32()) / 0x1p32; }

    auto next_signed_unit() noexcept -> double { return (next_unit() * 2.0) - 1.0; }

    auto next_index(std::size_t bound) noexcept -> std::size_t {
        return bound > std::numeric_limits<std::uint32_t>::max() ? static_cast<std::size_t>(next_u64() % bound)
                                                                 : static_cast<std::size_t>((std::uint64_t{next_u32()} * bound) >> static_cast<unsigned>(std::numeric_limits<std::uint32_t>::digits));
    }

    auto next_perturbation(double amplitude) noexcept -> Perturbation_3d {
        return {.dx = next_signed_unit() * amplitude, .dy = next_signed_unit() * amplitude, .dz = next_signed_unit() * amplitude};
    }

private:
    std::linear_congruential_engine<std::uint32_t, 1'664'525U, 1'013'904'223U, 0U> engine_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::random_access_range Range>
    requires std::ranges::sized_range<Range> && std::permutable<std::ranges::iterator_t<Range>>
auto shuffle(Range& range, Deterministic_lcg& lcg) noexcept(std::is_nothrow_swappable_v<std::ranges::range_reference_t<Range>>) -> void {
    const auto begin = std::ranges::begin(range);
    const auto at = [begin](std::size_t index) { return std::ranges::next(begin, static_cast<std::ranges::range_difference_t<Range>>(index)); };
    std::ranges::for_each(std::views::indices(std::ranges::size(range)) | std::views::drop(1) | std::views::reverse, [&](std::size_t upper) { std::ranges::iter_swap(at(upper), at(lcg.next_index(upper + 1U))); });
}

inline auto shuffled_indices(std::size_t count, Deterministic_lcg& lcg) -> std::vector<std::size_t> {
    auto indices = std::views::indices(count) | std::ranges::to<std::vector>();
    shuffle(indices, lcg);
    return indices;
}

}
