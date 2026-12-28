#include "stippling.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/structure_tensor.hxx"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "sites.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    Resource numbers;
    Resource mask;
    Resource sums;
    Resource axes;
    Resource links;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto totaled(Plan& plan, Resource darkness, const scheduling_resource& content) -> std::vector<Resource> {
    const auto halvings = std::bit_width(std::max(content.extent[0], content.extent[1]) - 1U);
    return std::ranges::fold_left(std::views::indices(halvings), std::pair{std::vector{darkness}, content}, [&](auto held, int) {
        auto& [levels, finer] = held;
        finer = halved(finer);
        levels.push_back(plan.run({.function = "imaging_stipple_total"}, finer, {.resources = {levels.back()}}));
        return held;
    }).first;
}

auto divided(Plan& plan, Resource darkness, Resource sites, const scheduling_resource& placed, Resource along, const Record& record, bool stretches) -> Ground {
    const auto [width, height, depth] = plan.picture(scheduling_format_any).extent;
    const auto count = placed.extent[0] * placed.extent[1];
    const auto owners = plan.scratch(scheduling::buffer(std::uint64_t{width} * height * sizeof(std::uint32_t), true));
    plan.update({.function = "imaging_stipple_claim", .grid = {placed.extent[0], placed.extent[1], 1U}, .cut = scheduling_axis_flags_all}, owners, {.resources = {sites, darkness}});
    const auto mask = plan.run({.function = "imaging_stipple_mask"}, plan.picture(scheduling_format_r8_unorm), {.resources = {owners}});
    const auto nearest = Nearest_sites::of(plan, texels_above(0U, 0.5F), mask, width, height).labels(plan, plan.picture(scheduling_format_rgba16_unorm));
    const auto axes = plan.scratch(placed);
    const auto links = plan.scratch(scheduling::buffer(std::uint64_t{count} * 2U * sizeof(std::uint32_t), true));
    plan.update({.function = "imaging_stipple_index", .grid = {placed.extent[0], placed.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        std::array{axes, links},
        {.resources = {sites, darkness, along}, .records = {record}});
    const auto labels = plan.picture(scheduling_format_r32_uint);
    const auto numbers = stretches ? plan.run({.function = "imaging_stipple_cells"}, labels, {.resources = {nearest, owners, sites, axes, links, darkness}, .records = {record}})
                                   : plan.run({.function = "imaging_stipple_ground"}, labels, {.resources = {nearest, owners}});
    return {.numbers = numbers, .mask = mask, .sums = numbered_sums(plan, darkness, numbers, pixels_of(labels, count), true), .axes = axes, .links = links};
}

auto carried(const imaging_stipple& stipple, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(within_limits(stipple, stipple.dots, stipple.rounds, stipple.stretch, stipple.dark_stretch, stipple.stretch_power, stipple.joining),
        within("greatest_radius", stipple.greatest_radius, stipple.least_radius, 1.0),
        within("motion.span", includes(request.held, imaging_stipple_role_motion) ? std::abs(double{stipple.motion.span}) : 1.0, least_normal, greatest_finite));
}

auto planned(const imaging_stipple& stipple, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_stipple_role_finished};
    return carried(stipple, request).transform([&] {
        const auto columns = static_cast<std::uint32_t>(std::ceil(std::sqrt(static_cast<double>(stipple.dots))));
        const auto placed = scheduling::standing_whole(plane(scheduling_format_rgba32_float, columns, (stipple.dots + columns - 1U) / columns));
        const Record record{stipple};
        const auto picture = plan.supplied(imaging_stipple_role_picture);
        const auto motion = plan.supplied(imaging_stipple_role_motion, plane(scheduling_format_any, 0U, 0U));
        const auto darkness = plan.run({.function = "imaging_stipple_darkness"}, plan.picture(scheduling_format_rg32_float), {.resources = {picture}, .records = {record}});
        const auto kept = stipple.rounds > 0U ? plan.kept(imaging_stipple_role_sites, as_role(imaging_stipple_role_sites, placed)) : scheduling::Kept{};
        const bool goes_on = kept.previous != Resource::none;
        const auto started = [&] {
            std::vector read{kept.previous, motion};
            read.append_range(totaled(plan, darkness, plan.picture(scheduling_format_r32_float)));
            return plan.run({.function = "imaging_stipple_start"}, placed, {.resources = std::move(read), .records = {record}});
        };
        const bool stands = goes_on && motion == Resource::none;
        const auto start = plan.holds(imaging_stipple_role_start) ? plan.supplied(imaging_stipple_role_start, placed) : stands ? kept.previous : started();
        const auto given = plan.supplied(imaging_stipple_role_form);
        const auto stamp = plan.supplied(imaging_stipple_role_stamp, scheduling::standing_whole(plane(scheduling_format_any, 0U, 0U)));
        const bool turns = std::max(stipple.stretch, stipple.dark_stretch) > 1.0F || stamp != Resource::none;
        const auto along = given != Resource::none || !turns
                               ? given
                               : form(plan, {{.picture = picture}}, plan.picture(scheduling_format_rgba16_float), stipple.uniformity * static_cast<float>(std::min(request.width, request.height)));
        const bool stretches = stipple.dark_stretch > 0.0F && stipple.joining < 1.0F && turns;
        const auto moved = [&](Resource held, Resource next) {
            const auto ground = divided(plan, darkness, held, placed, along, record, stretches);
            plan.update({.function = "imaging_stipple_move", .grid = {placed.extent[0], placed.extent[1], 1U}, .cut = scheduling_axis_flags_all},
                next,
                {.resources = {held, ground.numbers, ground.mask, ground.sums}, .records = {record}},
                scheduling_access_written);
            return next;
        };
        const auto near =
            std::ranges::fold_left(std::views::indices(goes_on ? 0U : std::max(stipple.rounds, 1U) - 1U), start, [&](Resource held, std::uint32_t) { return moved(held, plan.scratch(placed)); });
        const auto sites = plan.delivered(imaging_stipple_role_sites, stipple.rounds > 0U ? moved(near, kept.next) : near);
        const auto ground = divided(plan, darkness, sites, placed, along, record, stretches);
        const auto marks = plan.run({.function = "imaging_stipple_marks"}, placed, {.resources = {darkness, sites, ground.axes, ground.sums}, .records = {record}});
        plan.output({.function = "imaging_stipple_draw"},
            as_role(imaging_stipple_role_finished, plan.picture(scheduling_format_any)),
            {.resources = {picture, sites, marks, stamp, ground.links}, .records = {record}});
        return std::move(plan);
    });
}

}

extern "C" auto imaging_stipple_plan(const imaging_stipple* stipple, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*stipple, *request); }, storage, size, refusal);
}

}
