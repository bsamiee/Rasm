#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"
#include "ground.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Draws {
    std::uint32_t field;

    explicit Draws(const metal_seed_parameters& seed)
        : field{keyed(std::bit_cast<std::uint32_t>(seed.seed), seed.draw, seed.stream)} {}

    static auto keyed(std::same_as<std::uint32_t> auto... words) -> std::uint32_t {
        return std::ranges::fold_left(std::array{words...}, 0x9E3779B9U, [](std::uint32_t held, std::uint32_t word) static { return mixed_word(held ^ word); });
    }

    auto operator()(std::same_as<std::uint32_t> auto... words) const -> float { return std::ldexp(static_cast<float>(keyed(field, words...) >> 8U), -24); }
};

class Ground {
public:
    static constexpr auto axes = 3UZ;

    Ground(const simulation_growth_ground& stated, float step)
        : size_{simd_make_float3(stated.domain.size.x, stated.domain.size.y, stated.domain.size.z)} {
        const auto given = stated.openness != nullptr || stated.opening != nullptr;
        std::ranges::for_each(std::views::indices(axes), [&](std::size_t axis) {
            repeats_[axis] = std::span{stated.domain.lower}[axis] == simulation_side_periodic;
            flat_[axis] = axis == 2U && size_[axis] < step;
            counts_[axis] = given ? std::max(std::span{stated.cells}[axis], 1U) : 1U;
            side_[axis] = size_[axis] / static_cast<float>(counts_[axis]);
        });
        const auto total = std::size_t{counts_[0]} * counts_[1] * counts_[2];
#pragma clang unsafe_buffer_usage begin
        openness_ = {stated.openness, stated.openness != nullptr ? total : 0UZ};
        opening_ = {stated.opening, stated.opening != nullptr ? total : 0UZ};
#pragma clang unsafe_buffer_usage end
    }

    auto size() const -> simd_float3 { return size_; }

    auto flat() const -> bool { return flat_[2]; }

    auto repeats(std::size_t axis) const -> bool { return repeats_[axis]; }

    static auto lanes(std::invocable<std::size_t> auto lane) -> simd_float3 { return simd_make_float3(lane(0UZ), lane(1UZ), lane(2UZ)); }

    auto laid(simd_float3 place) const -> simd_float3 {
        return lanes([&](std::size_t axis) { return flat_[axis] ? 0.0F : place[axis]; });
    }

    auto nearest(simd_float3 way) const -> simd_float3 {
        return lanes([&](std::size_t axis) { return repeats_[axis] ? way[axis] - (size_[axis] * std::round(way[axis] / size_[axis])) : way[axis]; });
    }

    auto stated() const -> bool { return !openness_.empty(); }

    auto cells() const -> std::size_t { return std::size_t{counts_[0]} * counts_[1] * counts_[2]; }

    auto pitch(std::size_t axis) const -> float { return side_[axis]; }

    auto cell(simd_float3 place) const -> simd_int3 { return whole(place / side_); }

    auto cell(std::size_t row) const -> simd_int3 {
        const auto part = [&](std::size_t number) { return static_cast<std::int32_t>(number); };
        return simd_make_int3(part(row % counts_[0]), part(row / counts_[0] % counts_[1]), part(row / (std::size_t{counts_[0]} * counts_[1])));
    }

    auto middle(simd_int3 cell) const -> simd_float3 {
        return laid(lanes([&](std::size_t axis) { return (static_cast<float>(cell[axis]) + 0.5F) * side_[axis]; }));
    }

    auto row(simd_int3 cell) const -> std::optional<std::size_t> {
        const auto along = [&](std::size_t axis) -> std::int32_t {
            const auto count = static_cast<std::int32_t>(counts_[axis]);
            return flat_[axis] ? 0 : repeats_[axis] ? ((cell[axis] % count) + count) % count : cell[axis];
        };
        const auto at = simd_make_int3(along(0U), along(1U), along(2U));
        const bool within = std::ranges::all_of(std::views::indices(axes), [&](std::size_t axis) { return at[axis] >= 0 && at[axis] < static_cast<std::int32_t>(counts_[axis]); });
        const auto part = [&](std::size_t axis) { return static_cast<std::size_t>(at[axis]); };
        return within ? std::optional{part(0U) + (counts_[0] * (part(1U) + (counts_[1] * part(2U))))} : std::nullopt;
    }

    auto openness(simd_int3 cell) const -> float {
        return row(cell).transform([&](std::size_t at) { return openness_.empty() ? 1.0F : openness_[at]; }).value_or(0.0F);
    }

    auto openness(simd_float3 place) const -> float { return openness(cell(place)); }

    auto opening(simd_float3 place) const -> float {
        return row(cell(place)).transform([&](std::size_t at) { return opening_.empty() ? 0.0F : opening_[at]; }).value_or(std::numeric_limits<float>::infinity());
    }

    auto clear(simd_float3 from, simd_float3 way) const -> bool {
        const auto start = from / side_;
        const auto run = way / side_;
        const auto entered = [&](std::size_t axis, std::int32_t crossing) {
            const bool forward = run[axis] > 0.0F;
            const auto first = static_cast<std::int32_t>(std::floor(start[axis]));
            const auto border = forward ? first + 1 + crossing : first - crossing;
            const auto share = (static_cast<float>(border) - start[axis]) / run[axis];
            auto next = whole(start + (share * run));
            next[axis] = forward ? border : border - 1;
            return openness(next) > 0.0F;
        };
        const auto passes = [&](std::size_t axis) {
            const auto crossed = static_cast<std::int32_t>(std::abs(std::floor(start[axis] + run[axis]) - std::floor(start[axis])));
            return std::ranges::all_of(std::views::indices(flat_[axis] ? 0 : crossed), [&](std::int32_t crossing) { return entered(axis, crossing); });
        };
        return openness(from) > 0.0F && std::ranges::all_of(std::views::indices(axes), passes);
    }

private:
    static auto whole(simd_float3 place) -> simd_int3 {
        const auto lane = [&](std::size_t axis) { return static_cast<std::int32_t>(std::floor(place[axis])); };
        return simd_make_int3(lane(0U), lane(1U), lane(2U));
    }

    simd_float3 size_;
    simd_float3 side_{};
    std::array<bool, axes> repeats_{};
    std::array<bool, axes> flat_{};
    std::array<std::uint32_t, axes> counts_{};
    std::span<const float> openness_{};
    std::span<const float> opening_{};
};

class Buckets {
public:
    Buckets(const Ground& ground, float reach) {
        const auto most = std::int64_t{ground.flat() ? 2048 : 128};
        std::ranges::for_each(std::views::indices(Ground::axes), [&](std::size_t axis) {
            repeats_[axis] = ground.repeats(axis);
            counts_[axis] = axis == 2U && ground.flat() ? 1 : static_cast<std::int64_t>(std::clamp(std::floor(ground.size()[axis] / reach), 1.0F, static_cast<float>(most)));
            side_[axis] = ground.size()[axis] / static_cast<float>(counts_[axis]);
        });
        rows_.resize(static_cast<std::size_t>(counts_[0] * counts_[1] * counts_[2]));
    }

    auto add(simd_float3 place, std::uint32_t item) -> void {
        rows_[*row([&](std::size_t axis) { return at(place, axis); })].push_back(item);
    }

    auto near(simd_float3 place, std::invocable<std::uint32_t> auto visit) const -> void {
        const auto spans = std::array{span(0U), span(1U), span(2U)};
        std::ranges::for_each(std::views::indices(spans[0] * spans[1] * spans[2]), [&](std::int64_t index) {
            const std::array offsets{index % spans[0], index / spans[0] % spans[1], index / (spans[0] * spans[1])};
            const auto found = row([&](std::size_t axis) { return at(place, axis) + offsets[axis] - (spans[axis] / 2); });
            std::ranges::for_each(found.transform([&](std::size_t held) { return std::span{rows_[held]}; }).value_or(std::span<const std::uint32_t>{}), std::ref(visit));
        });
    }

private:
    auto span(std::size_t axis) const -> std::int64_t { return repeats_[axis] ? std::min(counts_[axis], std::int64_t{3}) : counts_[axis] > 1 ? 3 : 1; }

    auto at(simd_float3 place, std::size_t axis) const -> std::int64_t {
        const auto cell = static_cast<std::int64_t>(std::floor(place[axis] / side_[axis]));
        return repeats_[axis] ? cell : std::clamp(cell, std::int64_t{0}, counts_[axis] - 1);
    }

    auto row(std::invocable<std::size_t> auto cell) const -> std::optional<std::size_t> {
        const auto along = [&](std::size_t axis) { return repeats_[axis] ? ((cell(axis) % counts_[axis]) + counts_[axis]) % counts_[axis] : cell(axis); };
        const std::array held{along(0UZ), along(1UZ), along(2UZ)};
        const bool within = std::ranges::all_of(std::views::indices(Ground::axes), [&](std::size_t axis) { return held[axis] >= 0 && held[axis] < counts_[axis]; });
        return within ? std::optional{static_cast<std::size_t>(held[0] + (counts_[0] * (held[1] + (counts_[1] * held[2]))))} : std::nullopt;
    }

    simd_float3 side_{};
    std::array<bool, Ground::axes> repeats_{};
    std::array<std::int64_t, Ground::axes> counts_{};
    std::vector<std::vector<std::uint32_t>> rows_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto placed(packed_float3 position) -> simd_float3 { return simd_make_float3(position.x, position.y, position.z); }

inline auto unit(simd_float3 way) -> simd_float3 {
    const auto length = simd_length(way);
    return length > 0.0F ? way / length : simd_float3{};
}

inline auto bounded(const simulation_growth_ground& ground, float step) -> std::expected<void, scheduling_refusal> {
    const std::array sizes{ground.domain.size.x, ground.domain.size.y, ground.domain.size.z};
    const auto given = ground.openness != nullptr || ground.opening != nullptr;
    const auto held = [&](std::size_t axis) {
        const auto number = static_cast<std::uint32_t>(axis + 1U);
        const auto lower = std::span{ground.domain.lower}[axis] == simulation_side_periodic;
        const auto upper = std::span{ground.domain.upper}[axis] == simulation_side_periodic;
        return scheduling::within("ground.domain.size", double{sizes[axis]}, axis == 2U ? double{std::numeric_limits<float>::min()} : double{step}, double{std::numeric_limits<float>::max()}, number)
            .and_then([&] { return scheduling::within("ground.cells", given ? std::span{ground.cells}[axis] : 1.0, 1.0, double{1U << 14U}, number); })
            .and_then([&] { return scheduling::within("ground.domain.upper", lower == upper ? 0.0 : 1.0, 0.0, 0.0, number); });
    };
    return held(0U).and_then([&] { return held(1U); }).and_then([&] { return held(2U); });
}

}

#pragma clang assume_nonnull end
