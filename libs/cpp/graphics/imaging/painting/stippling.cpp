#include "stippling.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::halved;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Territory {
    Resource owners;
    Resource nearest;
    Resource sums;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cells_of(const imaging_stipple& stipple, const scheduling_request& request) -> imaging_stipple_cells {
    const auto columns = static_cast<std::uint32_t>(std::ceil(std::sqrt(static_cast<double>(stipple.dots))));
    return {.width = request.width, .height = request.height, .columns = columns, .rows = (stipple.dots + columns - 1U) / columns};
}

auto totaled(Plan& plan, Resource darkness, const scheduling_resource& content) -> std::vector<Resource> {
    const auto halvings = std::bit_width(std::max(content.extent[0], content.extent[1]) - 1U);
    return std::ranges::fold_left(std::views::indices(halvings), std::pair{std::vector{darkness}, content}, [&](auto held, int) {
        auto& [levels, finer] = held;
        finer = halved(finer);
        levels.push_back(plan.run({.function = "imaging_stipple_total"}, finer, {.resources = {levels.back()}}));
        return held;
    }).first;
}

auto divided(Plan& plan, const imaging_stipple_cells& cells, Resource darkness, Resource sites) -> Territory {
    constexpr imaging_distance_transform marked{
        .threshold = 0.5F, .first = 1U, .second = 0U, .complement = 0U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}
    };
    const auto owners = plan.scratch(scheduling::buffer(std::uint64_t{cells.width} * cells.height * sizeof(std::uint32_t), true));
    const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{cells.columns} * cells.rows * sizeof(imaging_stipple_sums), true));
    plan.update({.function = "imaging_stipple_claim", .grid = {cells.columns, cells.rows, 1U}, .cut = scheduling_axis_flags_all}, owners, {.resources = {sites}, .records = {Record{cells}}});
    const auto mask = plan.run({.function = "imaging_stipple_mask"}, plane(scheduling_format_r8_unorm, cells.width, cells.height), {.resources = {owners}, .records = {Record{cells}}});
    const auto nearest = Nearest_sites::of(plan, marked, mask, cells.width, cells.height).labels(plan, plane(scheduling_format_rgba16_unorm, cells.width, cells.height));
    plan.update({.function = "imaging_stipple_measure", .grid = {cells.width, cells.height, 1U}, .cut = scheduling_axis_flags_all},
        sums,
        {.resources = {darkness, nearest, owners}, .records = {Record{cells}}});
    return {.owners = owners, .nearest = nearest, .sums = sums};
}

auto carried(const imaging_stipple& stipple) -> std::expected<void, scheduling_refusal> {
    constexpr auto most_dots = 16'777'216.0;
    constexpr auto most_rounds = 64.0;
    return within("dots", stipple.dots, 1.0, most_dots)
        .and_then([&] { return within("rounds", stipple.rounds, 0.0, most_rounds); })
        .and_then([&] { return within("greatest_radius", stipple.greatest_radius, stipple.least_radius, 1.0); })
        .and_then([&] { return within("stretch", stipple.stretch, 1.0, std::numeric_limits<float>::max()); });
}

auto planned(const imaging_stipple& stipple, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_stipple_role_finished};
    return carried(stipple).transform([&] {
        const auto [width, height] = std::pair{request.width, request.height};
        const auto cells = cells_of(stipple, request);
        const auto supplied = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, width, height)); };
        const auto placed = plane(scheduling_format_rgba32_float, cells.columns, cells.rows);
        const auto tone = plane(scheduling_format_r32_float, width, height);
        const auto picture = supplied(imaging_stipple_role_picture);
        const auto darkness = plan.run({.function = "imaging_stipple_darkness"}, tone, {.resources = {picture}, .records = {Record{stipple}}});
        const auto started = [&] { return plan.run({.function = "imaging_stipple_start"}, placed, {.resources = totaled(plan, darkness, tone), .records = {Record{stipple}, Record{cells}}}); };
        const auto kept = stipple.rounds > 0U ? plan.kept(imaging_stipple_role_sites, as_role(imaging_stipple_role_sites, placed)) : scheduling::Kept{};
        const bool goes_on = kept.previous != Resource::none;
        const auto start = plan.holds(imaging_stipple_role_start) ? plan.supplied(imaging_stipple_role_start, placed) : goes_on ? kept.previous : started();
        const auto moved = [&](Resource held, Resource next) {
            const auto around = divided(plan, cells, darkness, held);
            plan.update({.function = "imaging_stipple_move", .grid = {cells.columns, cells.rows, 1U}, .cut = scheduling_axis_flags_all},
                next,
                {.resources = {held, around.owners, around.sums}, .records = {Record{stipple}, Record{cells}}},
                scheduling_access_written);
            return next;
        };
        const auto near =
            std::ranges::fold_left(std::views::indices(goes_on ? 0U : std::max(stipple.rounds, 1U) - 1U), start, [&](Resource held, std::uint32_t) { return moved(held, plan.scratch(placed)); });
        const auto sites = plan.delivered(imaging_stipple_role_sites, stipple.rounds > 0U ? moved(near, kept.next) : near);
        const auto around = divided(plan, cells, darkness, sites);
        const auto given = supplied(imaging_stipple_role_form);
        const bool turns = stipple.stretch > 1.0F || plan.holds(imaging_stipple_role_stamp);
        const auto along = given != Resource::none || !turns
                               ? given
                               : form(plan, {{.picture = picture}}, plane(scheduling_format_rgba16_float, width, height), stipple.uniformity * static_cast<float>(std::min(width, height)));
        plan.output({.function = "imaging_stipple_draw"},
            as_role(imaging_stipple_role_finished, plane(scheduling_format_any, width, height)),
            {.resources = {picture, darkness, around.nearest, sites, along, supplied(imaging_stipple_role_stamp), around.owners, around.sums}, .records = {Record{stipple}, Record{cells}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_stipple_plan(const imaging_stipple* stipple, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*stipple, *request); }, storage, size, refusal);
}
