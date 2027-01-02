#include "pixel_sort.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <ranges>

#include "data/parameters/parameter.h"
#include "graphics/imaging/analysis/sorting.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"

namespace graphics::imaging {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::constant;
using scheduling::everywhere;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texels;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto band_texels = 1U << 24U;
constexpr auto pair_of_levels = 0U;
constexpr auto pair_of_headings = 1U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pictures {
    Resource scene{};
    Resource mask{};
    Resource shares{};
    Resource motion{};
    std::array<Resource, 2> outputs{};
    Reach reach MEANING("How far a run reaches from a pixel in it");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reach_of(const imaging_spans& spans, std::uint32_t follows) -> Reach {
    const auto along = [](float pixels) static { return pixels < float{shading_grid_longest_side} ? texels(pixels + 1.0F) : everywhere.across; };
    const auto farthest = imaging_sort_reach(spans, follows);
    return {.across = along(farthest.x), .down = along(farthest.y)};
}

auto levels_of(Plan& plan, const imaging_sort& sort, const imaging_sort_frame& frame, const Pictures& pictures) -> Resource {
    const auto content = as_role(imaging_sort_role_levels, plan.picture(scheduling_format_rg16_float));
    constexpr scheduling_pass pass{.function = "imaging_sort_levels"};
    const auto read = [&](Resource previous) {
        return Reads{
            .resources = {pictures.scene, pictures.mask, previous, pictures.motion},
            .records = {Record{sort.spans}, Record{frame}, Record{sort.motion != nullptr ? *sort.motion : shading_motion_field{}}},
            .reach = {Reach{}, around(1U), sort.motion != nullptr ? everywhere : Reach{}, around(1U)}
        };
    };
    const auto steadied = [&] {
        const auto kept = plan.kept(pair_of_levels, content);
        plan.update(pass, kept.next, read(kept.previous), scheduling_access_written);
        return kept.next;
    };
    const bool held = plan.holds(imaging_sort_role_levels);
    const bool steady = sort.spans.margin > 0.0F || sort.hold > 0.0F;
    return steady && !held ? steadied() : held || sort.motion != nullptr || plan.wants(imaging_sort_role_levels) ? plan.run(pass, content, read(Resource::none)) : Resource::none;
}

auto headings_of(Plan& plan, const imaging_sort& sort, const imaging_sort_frame& frame, Resource motion) -> Resource {
    constexpr auto side = std::uint32_t{imaging_sort_heading_cell};
    const auto cells = [](std::uint32_t pixels) static { return (pixels + side - 1U) / side; };
    auto content = plane(scheduling_format_rgba16_float, cells(frame.width), cells(frame.height));
    content.step = side;
    const auto kept = plan.kept(pair_of_headings, content);
    plan.update({.function = "imaging_sort_headings"},
        kept.next,
        {.resources = {motion, kept.previous}, .records = {Record{*sort.motion}, Record{frame}}, .reach = {around(imaging_sort_heading_cell + 1U)}},
        scheduling_access_written);
    return kept.next;
}

auto move_pixels(Plan& plan,
    const scheduling_resource& grid,
    const imaging_sort& sort,
    const imaging_sort_frame& frame,
    const Pictures& pictures,
    imaging_sort_path path,
    std::array<Resource, 2> found,
    std::array<Reach, 3> reach) -> void {
    const auto weight = path == imaging_sort_path_field ? std::min(2.0F * static_cast<float>(pictures.reach.across), float{imaging_sort_walk_taps}) : 0.0F;
    plan.update(Plan::spread_over({.function = "imaging_sort_moves", .weight = weight}, grid),
        pictures.outputs,
        {.resources = {pictures.scene, found[0], found[1], pictures.shares},
            .records = {Record{sort.spans}, Record{frame}},
            .constants = {constant(imaging_sort_constant_path, path)},
            .reach = {reach[0], reach[1], reach[2], around(1U)}},
        scheduling_access_written);
}

auto sort_lines(Plan& plan, const imaging_sort& sort, imaging_sort_frame frame, const Pictures& pictures, Resource levels) -> void {
    const auto along = frame.upright != 0U ? frame.height : frame.width;
    const auto breadth = frame.upright != 0U ? frame.width : frame.height;
    const auto band = std::clamp(band_texels / along, 1U, breadth);
    std::ranges::for_each(std::views::indices(breadth) | std::views::stride(band), [&](std::uint32_t first) {
        frame.first = first;
        const auto table = plane(scheduling_format_rgba32_float, along, std::min(band, breadth - first));
        const auto keys = plan.run({.function = "imaging_sort_keys"},
            table,
            {.resources = {levels, pictures.scene, pictures.mask}, .records = {Record{sort.spans}, Record{frame}}, .reach = {pictures.reach, pictures.reach, pictures.reach}});
        const auto sorted = sorted_rows(plan, keys, keys, {.channel = 0}, table);
        move_pixels(plan, table, sort, frame, pictures, imaging_sort_path_lines, {sorted}, {pictures.reach});
    });
}

auto planned(const imaging_sort& sort, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const bool follows = sort.motion != nullptr;
    const auto path = follows ? motion_span(*sort.motion, scheduling::includes(request.held, imaging_sort_role_motion)) : std::expected<void, scheduling_refusal>{};
    return scheduling::every(
        scheduling::sized(request), scheduling::supplies(request, imaging_sort_role_scene, "scene"), within_limits(sort, sort.spans.margin, sort.spans.angle, sort.hold, sort.interval), path)
        .transform([&] {
            Plan plan{request, imaging_sort_role_picture};
            const auto any = plan.picture();
            const imaging_sort_frame frame{
                .origin = sort.origin,
                .width = request.width,
                .height = request.height,
                .upright = std::abs(std::sin(sort.spans.angle)) > std::abs(std::cos(sort.spans.angle)) ? 1U : 0U,
                .follows = follows ? 1U : 0U,
                .first = 0U,
                .kept = sort.hold > 0.0F ? std::exp(-sort.interval / sort.hold) : 0.0F,
                .interval = sort.interval
            };
            const Pictures pictures{
                .scene = plan.required(imaging_sort_role_scene, any),
                .mask = plan.supplied(imaging_sort_role_mask),
                .shares = plan.supplied(imaging_sort_role_share),
                .motion = follows ? plan.supplied(imaging_sort_role_motion, plane(scheduling_format_any, 0U, 0U)) : Resource::none,
                .outputs = {plan.wanted(imaging_sort_role_moves, plan.picture(scheduling_format_rg32_float)), plan.wanted(imaging_sort_role_picture, any)},
                .reach = reach_of(sort.spans, frame.follows)
            };
            const auto shuffled = [&] {
                const auto moves = plan.required(imaging_sort_role_moves, any);
                move_pixels(plan, any, sort, frame, pictures, imaging_sort_path_held, {moves}, {everywhere});
            };
            const auto walked = [&](Resource levels) {
                const auto cells = around(static_cast<std::uint16_t>(pictures.reach.across / imaging_sort_heading_cell + 1U));
                const auto headings = headings_of(plan, sort, frame, pictures.motion);
                move_pixels(plan, any, sort, frame, pictures, imaging_sort_path_field, {levels, headings}, {pictures.reach, pictures.reach, cells});
            };
            const auto made = [&] {
                const auto levels = levels_of(plan, sort, frame, pictures);
                follows ? walked(levels) : sort_lines(plan, sort, frame, pictures, levels);
            };
            plan.holds(imaging_sort_role_moves) ? shuffled() : made();
            return plan;
        });
}

}

SCHEDULING_PLAN(imaging_sort, imaging_sort, sort)

}
