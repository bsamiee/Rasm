#include "matching.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <numeric>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "grading.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(std::span<const imaging_match_region> regions, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto referred = [&](const imaging_match_region& region, std::uint32_t row) {
        const auto least = includes(request.held, imaging_match_role_changes + row - 1U) ? 0U : 1U;
        const auto& change = region.change;
        return every(within("regions.references", region.references, least, imaging_match_references, row),
            within("regions.anchors", region.anchors, 0U, imaging_color_moves_limit_rows, row),
            entry_within_limits<&imaging_match::regions>(region, row, change.limit, change.neutral_reach, change.protected_reach));
    };
    return every(sized(request), supplies(request, imaging_match_role_scene, "scene"), within("region_count", regions.size(), 1.0, imaging_match_regions)).and_then([&] {
        return each_row(regions, referred);
    });
}

// --- [TABLES]

auto fitted(Plan& plan, const imaging_match_fit& fit, std::uint32_t region, std::ranges::sized_range auto references, const scheduling_resource& table) -> Resource {
    const auto given = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
    const auto finished = as_role(imaging_match_role_changes + region, table);
    const auto steps = fit.rounds + fit.smoothing;
    const auto written = [&](std::uint32_t step) { return step + 1U == steps ? finished : table; };
    const auto scene = given(imaging_match_role_scene);
    const auto matte = given(imaging_match_role_mattes + region);
    std::array<std::array<Resource, 2>, imaging_match_references> sources{};
    std::ranges::transform(references, sources.begin(), [&](std::uint32_t at) { return std::array{given(imaging_match_role_references + at), given(imaging_match_role_reference_mattes + at)}; });
    const auto matched = std::ranges::fold_left(std::views::indices(fit.rounds), Resource::none, [&](Resource held, std::uint32_t round) {
        const auto [reference, part] = sources[round % references.size()];
        const Record record{imaging_match_round{.fit = fit, .round = round}};
        const auto curve = plan.run({.function = "imaging_match_curve", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups},
            plane(scheduling_format_r32_float, imaging_match_bins, 1U),
            {.resources = {scene, reference, matte, part, held}, .records = {record}});
        return plan.run({.function = "imaging_match_changed"}, written(round), {.resources = {held, curve}, .records = {record}});
    });
    return std::ranges::fold_left(
        std::views::iota(fit.rounds, steps), matched, [&](Resource held, std::uint32_t step) { return plan.run({.function = "imaging_match_smoothed"}, written(step), {.resources = {held}}); });
}

// --- [PICTURE]

auto firsts(std::span<const imaging_match_region> regions, std::uint32_t imaging_match_region::* count) {
    const auto counts = regions | std::views::transform(count);
    std::array<std::uint32_t, imaging_match_regions + 1U> starts{};
    std::partial_sum(counts.begin(), counts.end(), std::next(starts.begin()));
    return starts;
}

auto planned(const imaging_match& match, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto regions = borrowed(match.regions, match.region_count);
    const auto supplied = borrowed(match.anchors, match.anchor_count);
    return carried(regions, request).and_then([&] {
        const auto count = static_cast<std::uint32_t>(regions.size());
        const auto first_reference = firsts(regions, &imaging_match_region::references);
        const auto first_anchor = firsts(regions, &imaging_match_region::anchors);
        const auto& fit = match.fit;
        const auto references = [&](std::uint32_t region) { return std::views::iota(first_reference[region], first_reference[region + 1U]); };
        return every(within("regions.references", first_reference[count], 0.0, imaging_match_references),
            within("anchor_count", supplied.size(), first_anchor[count], greatest_finite),
            within_limits(match, fit.rounds, fit.side, fit.smoothing, fit.span, fit.peak))
            .and_then([&] {
                return every(each_row(supplied.first(first_anchor[count]),
                                 [](const imaging_color_move& anchor, std::uint32_t row) static { return entry_within_limits<&imaging_match::anchors>(anchor, row, anchor.reach); }),
                    each_row(std::views::indices(count), [&](std::uint32_t region, std::uint32_t row) {
                        const bool fitting = !includes(request.held, imaging_match_role_changes + region);
                        return each_row(references(region),
                            [&](std::uint32_t reference, std::uint32_t) { return supplies(request, imaging_match_role_references + reference, "regions.references", fitting, row); });
                    }));
            })
            .transform([&] {
                Plan plan{request, imaging_match_role_picture};
                const auto anchors = supplied.first(first_anchor[count]);
                const auto part = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
                const auto table = plane(scheduling_format_rgba16_float, fit.side * fit.side, fit.side);
                std::array<Resource, imaging_match_regions> changes{};
                std::ranges::transform(std::views::indices(count), changes.begin(), [&](std::uint32_t region) {
                    return plan.prepared(imaging_match_role_changes + region, table, [&](Plan& made) { return fitted(made, fit, region, references(region), table); });
                });
                const auto row = [](const imaging_match_region& region, std::uint32_t first) static {
                    return imaging_match_row{.change = region.change, .first_anchor = first, .anchors = region.anchors};
                };
                const Record record{imaging_match_pass{.regions = count, .peak = fit.peak}, std::views::zip_transform(row, regions, first_anchor)};

                // --- [ANCHORS]

                const auto content = scheduling::buffer<imaging_color_move>(std::max(anchors.size(), 1UZ), true);
                const auto moves = anchors.empty() ? plan.scratch(content)
                                                   : plan.run({.function = "imaging_match_anchored", .grid = {static_cast<std::uint32_t>(anchors.size()), 1U, 1U}, .cut = scheduling_axis_flags_x},
                                                         content,
                                                         {.resources = {std::from_range, changes}, .records = {record, Record{anchors}}});

                // --- [REGIONS]

                const std::array inputs{plan.supplied(imaging_match_role_scene), part(imaging_match_role_kept)};
                std::array<Resource, imaging_match_regions> mattes{};
                std::ranges::transform(std::views::indices(count), mattes.begin(), [&](std::uint32_t region) { return part(imaging_match_role_mattes + region); });
                plan.output({.function = "imaging_match_applied", .weight = static_cast<float>(count)},
                    as_role(imaging_match_role_picture, plan.picture()),
                    {.resources = {std::from_range, std::views::concat(inputs, mattes, changes, std::views::single(moves))}, .records = {record}});
                return plan;
            });
    });
}

}

#pragma clang assume_nonnull end

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_match, imaging_match, match)

}
