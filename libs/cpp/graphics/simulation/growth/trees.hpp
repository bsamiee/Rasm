#pragma once

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/branches.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.h"
#include "ground.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Grown {
    simd_float3 place;
    float distance;
    float arrival;
    std::uint32_t parent{field_none};
    bool struck{};
};

struct Offspring {
    std::vector<float> reach;
    std::vector<bool> struck;
    std::vector<std::uint32_t> next;

    explicit Offspring(std::span<const Grown> grown)
        : reach(std::from_range, grown | std::views::transform(&Grown::distance)), struck(std::from_range, grown | std::views::transform(&Grown::struck)), next(grown.size(), field_none) {
        const auto leading = [&](std::uint32_t node) { return std::tuple{bool{struck[node]}, reach[node]}; };
        std::ranges::for_each(
            std::views::indices(static_cast<std::uint32_t>(grown.size())) | std::views::reverse | std::views::filter([&](std::uint32_t node) { return grown[node].parent != field_none; }),
            [&](std::uint32_t node) {
                const auto parent = grown[node].parent;
                next[parent] = next[parent] == field_none || leading(node) >= leading(next[parent]) ? node : next[parent];
                reach[parent] = std::max(reach[parent], reach[node]);
                struck[parent] = struck[parent] || struck[node];
            });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto bounded(const simulation_growth_girth& girth) -> std::expected<void, scheduling_refusal> {
    constexpr auto unbounded = double{std::numeric_limits<float>::max()};
    return scheduling::within("girth.tip", double{girth.tip}, 0.0, unbounded)
        .and_then([&] { return scheduling::within("girth.widest", double{girth.widest}, double{girth.tip}, unbounded); })
        .and_then([&] { return scheduling::within("girth.power", double{girth.power}, 1.0, 8.0); })
        .and_then([&] { return scheduling::within("girth.thickening", double{girth.thickening}, 0.0, 1.0); });
}

inline auto rowed(std::span<const Grown> grown, const simulation_growth_girth& girth, float least) -> std::vector<field_branch_station> {
    const Offspring offspring{grown};
    const auto nodes = std::views::indices(static_cast<std::uint32_t>(grown.size()));
    const auto starts = [&](std::uint32_t node) { return grown[node].parent == field_none; };
    const auto follows = [&](std::uint32_t node) { return !starts(node) && offspring.next[grown[node].parent] == node; };

    std::vector<bool> kept(grown.size());
    std::vector<std::uint32_t> order(grown.size());
    std::ranges::for_each(nodes, [&](std::uint32_t node) {
        const auto parent = grown[node].parent;
        const auto fork = [&] { return offspring.struck[node] || offspring.reach[node] - grown[parent].distance >= least; };
        kept[node] = starts(node) || (kept[parent] && (follows(node) || fork()));
        order[node] = starts(node) || offspring.struck[node] ? 0U : order[parent] + (follows(node) ? 0U : 1U);
    });

    std::vector<float> joined(grown.size());
    std::vector<float> radius(grown.size());
    std::ranges::for_each(nodes | std::views::reverse | std::views::filter([&](std::uint32_t node) { return bool{kept[node]}; }), [&](std::uint32_t node) {
        const auto parent = grown[node].parent;
        radius[node] = joined[node] > 0.0F ? std::min(std::pow(joined[node], 1.0F / girth.power), girth.widest) : girth.tip;
        const auto thickened = [&] { return std::pow(radius[node] + (girth.thickening * (grown[node].distance - grown[parent].distance)), girth.power); };
        std::ranges::for_each(std::views::single(parent) | std::views::filter([](std::uint32_t held) static { return held != field_none; }), [&](std::uint32_t held) { joined[held] += thickened(); });
    });

    auto heads = nodes | std::views::filter([&](std::uint32_t node) { return kept[node] && !follows(node); }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(heads, {}, [&](std::uint32_t head) { return std::tuple{order[head], grown[head].arrival, head}; });

    std::vector<field_branch_station> rows;
    std::vector<std::uint32_t> numbers(grown.size());
    rows.reserve(static_cast<std::size_t>(std::ranges::count(kept, true)));
    const auto write = [&](std::uint32_t node) {
        const auto& held = grown[node];
        rows.push_back(
            {.position = {held.place.x, held.place.y, held.place.z},
                .radius = radius[node],
                .distance = held.distance,
                .arrival = held.arrival,
                .parent = starts(node) ? 0U : numbers[held.parent],
                .order = order[node]});
        numbers[node] = static_cast<std::uint32_t>(rows.size());
        return offspring.next[node];
    };
    std::ranges::for_each(heads, [&](std::uint32_t head) { data::outcomes::iterate(write(head), [&](std::uint32_t next) { return next != field_none ? std::optional{write(next)} : std::nullopt; }); });
    return rows;
}

template <std::invocable Operation>
    requires std::same_as<std::invoke_result_t<Operation>, std::expected<std::vector<field_branch_station>, scheduling_refusal>>
auto written(Operation operation, field_branch_station* _Nullable stations, std::size_t capacity, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
#pragma clang unsafe_buffer_usage begin
    const std::span room{stations, stations != nullptr ? capacity : 0UZ};
    const std::span told{refusal, refusal != nullptr ? 1UZ : 0UZ};
#pragma clang unsafe_buffer_usage end
    const auto refused = [&](const scheduling_refusal& reason) {
        std::ranges::fill(told, reason);
        return 0UZ;
    };
    try {
        const auto count = std::invoke(std::move(operation)).transform([&](const std::vector<field_branch_station>& rows) {
            std::ranges::copy(rows | std::views::take(rows.size() <= room.size() ? rows.size() : 0UZ), room.begin());
            return rows.size();
        });
        return count ? *count : refused(count.error());
    } catch (const std::exception&) {
        return refused({});
    }
}

}

#pragma clang assume_nonnull end
