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

inline auto score_quantiles(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& scores, const scheduling_resource& table) -> scheduling::Resource {
    constexpr auto most = 1U << 20U;
    auto levels = std::views::iota(0U) | std::views::transform([&](std::uint32_t halvings) { return level_of(scores, halvings); });
    const auto sampled = *std::ranges::find_if(levels, [](const scheduling_resource& level) static { return std::uint64_t{level.extent[0]} * level.extent[1] <= most; });
    const std::array samples{sampled.extent[0], sampled.extent[1]};
    const auto count = samples[0] * samples[1];
    const std::vector lanes(4U, scheduling::pairs(count));
    const auto drawn = plan.run({.function = "imaging_score_samples", .grid = {samples[0], samples[1], 1U}}, lanes, {.resources = {picture}, .records = {scheduling::Record{samples}}});
    const auto ordered = [&](scheduling::Resource lane) { return scheduling::sorted(plan, lane, {.capacity = count, .first = 0U, .last = 32U, .descending = 0U}); };
    return plan.run({.function = "imaging_score_quantiles"},
        scheduling::plane(table.format, table.extent[0], 1U),
        {.resources = drawn | std::views::transform(ordered) | std::ranges::to<std::vector>(), .records = {scheduling::Record{count}}});
}

inline auto score_levels(scheduling::Plan& plan, scheduling::Resource picture, scheduling::Resource quantiles, const scheduling_resource& scores, const scheduling_resource& table)
    -> scheduling::Resource {
    const auto& [width, height, _] = scores.extent;
    const auto whole = plan.run(
        {.function = "imaging_score_values", .weight = static_cast<float>(std::bit_width(table.extent[0]))}, scheduling::plane(scores.format, width, height), {.resources = {picture, quantiles}});
    return leveled(plan, whole, scores, scores.levels, {.reduction = imaging_pyramid_reduction_mean});
}

inline auto score_means(scheduling::Plan& plan, scheduling::Resource levels, scheduling::Resource quantiles, const scheduling_resource& table) -> scheduling::Resource {
    const auto hidden = plan.run(
        {.function = "imaging_score_hidden", .grid = {table.extent[1], 1U, 1U}, .unit = scheduling_unit_simdgroups}, scheduling::plane(table.format, table.extent[1], 1U), {.resources = {levels}});
    return plan.run({.function = "imaging_score_means", .weight = static_cast<float>(table.extent[0])}, table, {.resources = {quantiles, hidden}});
}

inline auto scored(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& scores, const scheduling_resource& table) -> Scored_picture {
    const auto quantiles = score_quantiles(plan, picture, scores, table);
    const auto levels = score_levels(plan, picture, quantiles, scores, table);
    return {.scores = levels, .table = score_means(plan, levels, quantiles, table)};
}

template <std::invocable<scheduling::Plan&> Read>
auto kept_scores(scheduling::Plan& plan, Read read, const scheduling_resource& scores, const scheduling_resource& table) -> Scored_picture {
    const auto from_table = [&](scheduling::Plan& into) { return score_levels(into, std::invoke(read, into), into.required(table.role, table), scores, table); };
    const auto from_levels = [&](scheduling::Plan& into) { return score_means(into, into.required(scores.role, scores), score_quantiles(into, std::invoke(read, into), scores, table), table); };
    const auto both = [&](scheduling::Plan& into) { return scored(into, std::invoke(read, into), scores, table); };
    const auto together = [&] {
        const auto [pyramid, means] = plan.prepared(std::array{scores, table}, both);
        return Scored_picture{.scores = pyramid, .table = means};
    };
    const auto completed = [&] { return Scored_picture{.scores = plan.prepared(scores.role, scores, from_table), .table = plan.prepared(table.role, table, from_levels)}; };
    return plan.holds(scores.role) || plan.holds(table.role) ? completed() : plan.wants(scores.role) || plan.wants(table.role) ? both(plan) : together();
}

}

#pragma clang assume_nonnull end
