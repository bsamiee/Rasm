#include "matching.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "grading.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto firsts(std::span<const imaging_match_region> regions, std::uint32_t imaging_match_region::* count) -> std::vector<std::uint32_t> {
    const auto counts = regions | std::views::transform(count) | std::ranges::to<std::vector>();
    std::vector<std::uint32_t> starts(counts.size() + 1U);
    std::partial_sum(counts.begin(), counts.end(), std::next(starts.begin()));
    return starts;
}

// --- [REFUSALS]

auto carried(const imaging_match& match, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest_side = 16384.0;
    constexpr double most_rounds = 256.0;
    constexpr double longest_table = 128.0;
    constexpr double most_smoothing = 64.0;
    constexpr auto smallest = double{std::numeric_limits<float>::min()};
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    const auto& fit = match.fit;
    const auto regions = listed(match.regions, match.region_count);
    const auto holds = [&](std::uint32_t role) { return (request.held >> role & 1U) != 0U; };
    const auto referred = [&] {
        return std::ranges::fold_left(std::views::indices(regions.size()), std::expected<void, scheduling_refusal>{}, [&](const auto& held, std::size_t at) {
            const auto row = static_cast<std::uint32_t>(at);
            const auto least = holds(imaging_match_role_changes + row) ? 0U : 1U;
            return held.and_then([&] { return within("regions.references", regions[at].references, least, imaging_match_references, row + 1U); }).and_then([&] {
                return within("regions.anchors", regions[at].anchors, 0U, imaging_color_moves_limit_rows, row + 1U);
            });
        });
    };
    return within("width", request.width, 1.0, longest_side)
        .and_then([&] { return within("height", request.height, 1.0, longest_side); })
        .and_then([&] { return within("scene", holds(imaging_match_role_scene) ? 1.0 : 0.0, 1.0, 1.0); })
        .and_then([&] { return within("region_count", regions.size(), 1.0, imaging_match_regions); })
        .and_then(referred)
        .and_then([&] { return within("regions.references", firsts(regions, &imaging_match_region::references).back(), 0.0, imaging_match_references); })
        .and_then([&] { return within("anchor_count", listed(match.anchors, match.anchor_count).size(), firsts(regions, &imaging_match_region::anchors).back(), greatest); })
        .and_then([&] { return within("fit.rounds", fit.rounds, 1.0, most_rounds); })
        .and_then([&] { return within("fit.side", fit.side, 2.0, longest_table); })
        .and_then([&] { return within("fit.smoothing", fit.smoothing, 0.0, most_smoothing); })
        .and_then([&] { return within("fit.span", double{fit.span}, smallest, greatest); })
        .and_then([&] { return within("fit.peak", double{fit.peak}, smallest, greatest); });
}

// --- [TABLES]

auto fitted(Plan& plan, const imaging_match_fit& fit, std::uint32_t region, std::span<const std::uint32_t> references) -> Resource {
    const auto given = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
    const auto table = plane(scheduling_format_rgba16_float, fit.side * fit.side, fit.side);
    const auto finished = as_role(imaging_match_role_changes + region, table);
    const auto steps = fit.rounds + fit.smoothing;
    const auto written = [&](std::uint32_t step) { return step + 1U == steps ? finished : table; };
    const auto scene = given(imaging_match_role_scene);
    const auto matte = given(imaging_match_role_mattes + region);
    const auto sources = references
                         | std::views::transform([&](std::uint32_t at) { return std::array{given(imaging_match_role_references + at), given(imaging_match_role_reference_mattes + at)}; })
                         | std::ranges::to<std::vector>();
    const auto matched = std::ranges::fold_left(std::views::indices(fit.rounds), Resource::none, [&](Resource held, std::uint32_t round) {
        const auto [reference, part] = sources[round % sources.size()];
        const Record record{imaging_match_round{.fit = fit, .round = round}};
        const auto curve = plan.run({.function = "imaging_match_curve", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups},
            plane(scheduling_format_r32_float, match_bins, 1U),
            {.resources = {scene, reference, matte, part, held}, .records = {record}});
        return plan.run({.function = "imaging_match_changed"}, written(round), {.resources = {held, curve}, .records = {record}});
    });
    return std::ranges::fold_left(
        std::views::iota(fit.rounds, steps), matched, [&](Resource held, std::uint32_t step) { return plan.run({.function = "imaging_match_smoothed"}, written(step), {.resources = {held}}); });
}

// --- [PICTURE]

auto planned(const imaging_match& match, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(match, request).transform([&] {
        Plan plan{request, imaging_match_role_picture};
        const auto regions = listed(match.regions, match.region_count);
        const auto count = static_cast<std::uint32_t>(regions.size());
        const auto first_reference = firsts(regions, &imaging_match_region::references);
        const auto first_anchor = firsts(regions, &imaging_match_region::anchors);
        const auto anchors = listed(match.anchors, match.anchor_count).first(first_anchor.back());
        const auto part = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
        const auto table = plane(scheduling_format_rgba16_float, match.fit.side * match.fit.side, match.fit.side);
        auto changes = std::views::indices(count) | std::views::transform([&](std::uint32_t region) {
            const auto references = std::views::iota(first_reference[region], first_reference[region + 1U]) | std::ranges::to<std::vector>();
            return plan.prepared(imaging_match_role_changes + region, table, [&](Plan& made) { return fitted(made, match.fit, region, references); });
        }) | std::ranges::to<std::vector>();
        changes.resize(imaging_match_regions, Resource::none);
        const auto rows = std::views::indices(count) | std::views::transform([&](std::uint32_t region) {
            return imaging_match_row{.change = regions[region].change, .first_anchor = first_anchor[region], .anchors = regions[region].anchors};
        }) | std::ranges::to<std::vector>();
        const Record record{imaging_match_pass{.regions = count, .peak = match.fit.peak}, rows};

        // --- [ANCHORS]

        const auto moves = plan.scratch(scheduling::buffer(std::max(anchors.size(), 1UZ) * sizeof(Imaging_color_move), true));
        std::ranges::for_each(std::views::single(static_cast<std::uint32_t>(anchors.size())) | std::views::filter([](std::uint32_t colors) static { return colors > 0U; }), [&](std::uint32_t colors) {
            plan.update({.function = "imaging_match_anchored", .grid = {colors, 1U, 1U}, .cut = scheduling_axis_flags_x},
                moves,
                {.resources = changes, .records = {record, Record{anchors}}},
                scheduling_access_written);
        });

        // --- [REGIONS]

        std::vector reads{plan.supplied(imaging_match_role_scene, plane(scheduling_format_any, request.width, request.height)), part(imaging_match_role_kept)};
        reads.append_range(std::views::indices(std::uint32_t{imaging_match_regions})
                           | std::views::transform([&](std::uint32_t region) { return region < count ? part(imaging_match_role_mattes + region) : Resource::none; }));
        reads.append_range(changes);
        reads.push_back(moves);
        plan.run({.function = "imaging_match_applied", .weight = static_cast<float>(count)},
            as_role(imaging_match_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = std::move(reads), .records = {record}});
        return plan;
    });
}

}

}

#pragma clang assume_nonnull end

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_match_plan(const imaging_match* match, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*match, *request); }, storage, size, refusal);
}
