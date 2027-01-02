#include "stippling.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/structure_tensor.hxx"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "sites.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::includes;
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

auto carried(const imaging_stipple& stipple, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(scheduling::sized(request),
        scheduling::supplies(request, imaging_stipple_role_picture, "picture"),
        within_limits(stipple),
        within("greatest_radius", stipple.greatest_radius, stipple.least_radius, 1.0),
        motion_span(stipple.motion, includes(request.held, imaging_stipple_role_motion)));
}

auto planned(const imaging_stipple& stipple, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_stipple_role_finished};
    return carried(stipple, request).transform([&] {
        const auto [width, height] = std::array{request.width, request.height};
        const auto columns = static_cast<std::uint32_t>(std::ceil(std::sqrt(static_cast<double>(stipple.dots))));
        const auto placed = scheduling::standing_whole(plane(scheduling_format_rgba32_float, columns, (stipple.dots + columns - 1U) / columns));
        const auto count = placed.extent[0] * placed.extent[1];
        const auto labels = plan.picture(scheduling_format_r32_uint);
        const auto pixels = pixels_of(labels, count);
        const Record record{stipple};
        const auto picture = plan.supplied(imaging_stipple_role_picture);
        const auto map = plane(scheduling_format_any, 0U, 0U);
        const auto motion = plan.supplied(imaging_stipple_role_motion, map);
        const auto darkness = plan.run({.function = "imaging_stipple_darkness"}, plan.picture(scheduling_format_rg32_float), {.resources = {picture}, .records = {record}});
        const auto kept = plan.kept(as_role(imaging_stipple_role_sites, placed));
        const auto supplied = plan.supplied(imaging_stipple_role_start, placed);
        const auto rounds = kept.previous != Resource::none && supplied == Resource::none ? 1U : stipple.rounds;
        const auto fixed = supplied != Resource::none ? supplied : motion == Resource::none ? kept.previous : Resource::none;
        const auto totals = [&] {
            std::vector read{kept.previous, motion, darkness};
            std::ranges::for_each(halvings(plan.picture(scheduling_format_r32_float)) | std::views::drop(1),
                [&](const scheduling_resource& level) { read.push_back(plan.run({.function = "imaging_stipple_total"}, level, {.resources = {read.back()}})); });
            return read;
        };
        const auto started = [&] {
            const auto target = rounds == 0U ? kept.next : plan.scratch(placed);
            plan.update({.function = "imaging_stipple_start"},
                target,
                {.resources = fixed == Resource::none ? totals() : std::vector{fixed, Resource::none, darkness}, .records = {record}},
                scheduling_access_written);
            return target;
        };
        const auto start = fixed != Resource::none && rounds > 0U ? fixed : started();
        const auto given = plan.supplied(imaging_stipple_role_form, map);
        const auto stamp = plan.supplied(imaging_stipple_role_stamp, scheduling::standing_whole(plane(scheduling_format_any, 0U, 0U)));
        const bool turns = std::max(stipple.stretch, stipple.dark_stretch) > 1.0F || stamp != Resource::none;
        const auto along =
            given != Resource::none || !turns ? given : form(plan, picture, plan.picture(scheduling_format_rgba16_float), stipple.uniformity * static_cast<float>(std::min(width, height)));
        const bool stretches = stipple.dark_stretch > 0.0F && stipple.joining < 1.0F && turns;
        const auto indexed = [&](Resource sites) {
            const std::array targets{plan.scratch(placed), plan.scratch(scheduling::buffer<std::uint32_t>(std::uint64_t{count} * 2U, true))};
            plan.update({.function = "imaging_stipple_index"}, targets, {.resources = {sites, darkness, along}, .records = {record}});
            return targets;
        };
        const auto divided = [&](Resource sites, bool drawing) -> Ground {
            const auto owners = plan.scratch(scheduling::buffer<std::uint32_t>(std::uint64_t{width} * height, true));
            plan.update(Plan::spread_over({.function = "imaging_stipple_claim"}, placed), owners, {.resources = {sites, darkness}, .records = {Record{stipple.dots}}});
            const auto mask = plan.run({.function = "imaging_stipple_mask"}, plan.picture(scheduling_format_r8_unorm), {.resources = {owners}});
            const auto nearest = Nearest_sites::of(plan, texels_above(0U, 0.5F), mask, width, height).storage;
            const auto [axes, links] = drawing || stretches ? indexed(sites) : std::array{Resource::none, Resource::none};
            const auto numbers = plan.run({.function = "imaging_stipple_cells"},
                labels,
                {.resources = stretches ? std::vector{nearest, owners, sites, axes, links, darkness} : std::vector{nearest, owners},
                    .records = stretches ? std::vector{record} : std::vector<Record>{},
                    .constants = {scheduling::constant(imaging_stipple_constant_stretches, stretches)}});
            return {.numbers = numbers, .mask = mask, .sums = numbered_sums(plan, darkness, numbers, pixels, true), .axes = axes, .links = links};
        };
        const auto moved = std::ranges::fold_left(std::views::indices(rounds), start, [&](Resource held, std::uint32_t round) {
            const auto ground = divided(held, false);
            const auto next = round + 1U == rounds ? kept.next : plan.scratch(placed);
            plan.update({.function = "imaging_stipple_move"}, next, {.resources = {held, ground.numbers, ground.mask, ground.sums}, .records = {record}}, scheduling_access_written);
            return next;
        });
        const auto sites = plan.delivered(imaging_stipple_role_sites, moved);
        const auto ground = divided(sites, true);
        const auto marks = plan.run({.function = "imaging_stipple_marks"}, placed, {.resources = {darkness, sites, ground.axes, ground.sums}, .records = {record}});
        plan.output({.function = "imaging_stipple_draw"}, as_role(imaging_stipple_role_finished, plan.picture()), {.resources = {picture, sites, marks, stamp, ground.links}, .records = {record}});
        return std::move(plan);
    });
}

}

SCHEDULING_PLAN(imaging_stipple, imaging_stipple, stipple)

}
