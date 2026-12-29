#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "pyramids.h"
#include "pyramids.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scored_picture {
    scheduling::Resource scores;
    scheduling::Resource table;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto score_table(const scheduling_resource& scores) -> scheduling_resource { return scheduling::plane(scheduling_format_rgba32_float, 1U << 10U, std::max(scores.levels, 1U)); }

inline auto scored(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& scores, const scheduling_resource& table) -> Scored_picture {
    constexpr auto most = 1U << 20U;
    const auto& [width, height, _] = scores.extent;
    auto levels = std::views::iota(0U) | std::views::transform([&](std::uint32_t halvings) { return level_of(scores, halvings); });
    const auto sampled = *std::ranges::find_if(levels, [](const scheduling_resource& level) static { return std::uint64_t{level.extent[0]} * level.extent[1] <= most; });
    const std::array samples{sampled.extent[0], sampled.extent[1]};
    const auto count = samples[0] * samples[1];
    const std::vector lanes(4U, scheduling::pairs(count));
    const auto drawn = plan.run({.function = "imaging_score_samples", .grid = {samples[0], samples[1], 1U}}, lanes, {.resources = {picture}, .records = {scheduling::Record{samples}}});
    const auto ordered = [&](scheduling::Resource lane) { return scheduling::sorted(plan, lane, {.capacity = count, .first = 0U, .last = 32U, .descending = 0U}); };
    const auto quantiles = plan.run({.function = "imaging_score_quantiles"},
        scheduling::plane(table.format, table.extent[0], 1U),
        {.resources = drawn | std::views::transform(ordered) | std::ranges::to<std::vector>(), .records = {scheduling::Record{count}}});
    const auto whole = plan.run(
        {.function = "imaging_score_values", .weight = static_cast<float>(std::bit_width(table.extent[0]))}, scheduling::plane(scores.format, width, height), {.resources = {picture, quantiles}});
    const auto held = leveled(plan, whole, scores, scores.levels, {.reduction = imaging_pyramid_reduction_mean});
    const auto hidden = plan.run(
        {.function = "imaging_score_hidden", .grid = {table.extent[1], 1U, 1U}, .unit = scheduling_unit_simdgroups}, scheduling::plane(table.format, table.extent[1], 1U), {.resources = {held}});
    return {.scores = held, .table = plan.run({.function = "imaging_score_means", .weight = static_cast<float>(table.extent[0])}, table, {.resources = {quantiles, hidden}})};
}

template <std::invocable<scheduling::Plan&> Read>
auto kept_scores(scheduling::Plan& plan, Read read, const scheduling_resource& scores, const scheduling_resource& table) -> Scored_picture {
    const auto made = [=](scheduling::Plan& apart) { return scored(apart, std::invoke(read, apart), scores, table); };
    return {.scores = plan.prepared(scores.role, scores, [=](scheduling::Plan& apart) { return made(apart).scores; }), .table = plan.prepared(table.role, table, [=](scheduling::Plan& apart) {
                return made(apart).table;
            })};
}

}

#pragma clang assume_nonnull end
