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
    std::vector<Resource> levels{darkness};
    std::ranges::fold_left(std::views::indices(halvings), content, [&](const scheduling_resource& finer, int) {
        const auto level = halved(finer);
        levels.push_back(plan.run({.function = "imaging_stipple_total"}, level, {.resources = {levels.back()}}));
        return level;
    });
    return levels;
}

auto divided(Plan& plan, const imaging_stipple_cells& cells, Resource darkness, Resource sites) -> Territory {
    constexpr imaging_distance_transform marked{
        .threshold = 0.5F, .first = 1U, .second = 0U, .complement = 0U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}
    };
    const auto words = [&](std::uint64_t count) { return plan.scratch(scheduling::buffer(count * sizeof(std::uint32_t), true)); };
    const auto owners = words(std::uint64_t{cells.width} * cells.height);
    const auto sums = words(std::uint64_t{stipple_sum_words} * cells.columns * cells.rows);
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
        const auto started = [&] {
            return plan.run({.function = "imaging_stipple_start"},
                stipple.rounds == 0U ? as_role(imaging_stipple_role_sites, placed) : placed,
                {.resources = totaled(plan, darkness, tone), .records = {Record{stipple}, Record{cells}}});
        };
        const auto start = plan.holds(imaging_stipple_role_start) ? plan.supplied(imaging_stipple_role_start, placed) : started();
        const auto sites = std::ranges::fold_left(std::views::indices(stipple.rounds), start, [&](Resource held, std::uint32_t round) {
            const auto around = divided(plan, cells, darkness, held);
            return plan.run({.function = "imaging_stipple_move"},
                round + 1U == stipple.rounds ? as_role(imaging_stipple_role_sites, placed) : placed,
                {.resources = {held, around.owners, around.sums}, .records = {Record{stipple}, Record{cells}}});
        });
        const auto measured = [&] {
            const auto deviation = stipple.uniformity * static_cast<float>(std::min(width, height));
            return plan.holds(imaging_stipple_role_form) ? supplied(imaging_stipple_role_form) : form(plan, {{.picture = picture}}, plane(scheduling_format_rgba16_float, width, height), deviation);
        };
        const auto around = divided(plan, cells, darkness, sites);
        const auto along = stipple.stretch > 1.0F || plan.holds(imaging_stipple_role_stamp) ? measured() : Resource::none;
        plan.run({.function = "imaging_stipple_draw"},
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
