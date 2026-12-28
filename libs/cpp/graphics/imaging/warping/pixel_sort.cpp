#include "pixel_sort.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>

#include "graphics/imaging/analysis/sorting.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto band_texels = 1U << 24U;
constexpr auto heading_cell = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pictures {
    Resource scene;
    Resource mask;
    Resource shares;
    Resource motion;
    std::array<Resource, 2> outputs;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto as_kept(std::uint32_t role, scheduling_resource content) -> scheduling_resource {
    content.role = role;
    return content;
}

auto levels_of(Plan& plan, const imaging_sort& sort, const imaging_sort_frame& frame, const Pictures& pictures) -> Resource {
    const auto content = plane(scheduling_format_rg16_float, frame.width, frame.height);
    const scheduling_pass pass{.function = "imaging_sort_levels", .grid = {frame.width, frame.height, 1U}, .cut = scheduling_axis_flags_all};
    const auto read = [&](Resource previous) {
        return scheduling::Reads{
            .resources = {pictures.scene, pictures.mask, previous, pictures.motion}, .records = {Record{sort.spans}, Record{frame}, Record{sort.motion != nullptr ? *sort.motion : motion_field{}}}
        };
    };
    const auto steadied = [&] {
        const auto kept = plan.kept(imaging_sort_pair_levels, as_kept(imaging_sort_role_levels, content));
        plan.update(pass, kept.next, read(kept.previous), scheduling_access_written);
        return kept.next;
    };
    const bool steady = !plan.holds(imaging_sort_role_levels) && (sort.spans.margin > 0.0F || sort.hold > 0.0F);
    return steady ? steadied() : plan.run(pass, as_role(imaging_sort_role_levels, content), read(Resource::none));
}

auto headings_of(Plan& plan, const imaging_sort& sort, const imaging_sort_frame& frame, Resource motion) -> Resource {
    const auto cells = [](std::uint32_t pixels) static { return (pixels + heading_cell - 1U) / heading_cell; };
    const auto content = plane(scheduling_format_rgba16_float, cells(frame.width), cells(frame.height));
    const scheduling_pass pass{.function = "imaging_sort_headings", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all};
    const auto kept = plan.kept(imaging_sort_pair_headings, content);
    plan.update(pass, kept.next, {.resources = {motion, kept.previous}, .records = {Record{*sort.motion}, Record{frame}}}, scheduling_access_written);
    return kept.next;
}

auto sort_lines(Plan& plan, const imaging_sort& sort, imaging_sort_frame frame, const Pictures& pictures, Resource levels) -> void {
    const auto along = frame.upright != 0U ? frame.height : frame.width;
    const auto breadth = frame.upright != 0U ? frame.width : frame.height;
    const auto band = std::clamp(band_texels / along, 1U, breadth);
    std::ranges::for_each(std::views::indices((breadth - 1U) / band + 1U), [&](std::uint32_t index) {
        frame.first = index * band;
        const auto table = plane(scheduling_format_rgba32_float, along, std::min(band, breadth - frame.first));
        const auto keys = plan.run({.function = "imaging_sort_keys"}, table, {.resources = {levels, pictures.scene, pictures.mask}, .records = {Record{sort.spans}, Record{frame}}});
        const auto sorted = sorted_rows(plan, keys, keys, {.channel = 0}, table);
        plan.update({.function = "imaging_sort_lines", .grid = {along, table.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            pictures.outputs,
            {.resources = {pictures.scene, sorted, pictures.shares}, .records = {Record{sort.spans}, Record{frame}}},
            scheduling_access_written);
    });
}

auto planned(const imaging_sort& sort, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    return within("spans.angle", sort.spans.angle, -greatest, greatest)
        .and_then([&] { return within("spans.margin", sort.spans.margin, 0.0, greatest); })
        .and_then([&] { return within("hold", sort.hold, 0.0, std::numeric_limits<double>::infinity()); })
        .and_then([&] { return within("interval", sort.interval, 0.0, greatest); })
        .transform([&] {
            Plan plan{request, imaging_sort_role_picture};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const auto asked = [&](imaging_sort_role role, const scheduling_resource& content) { return plan.wants(role) ? plan.result(role, content) : Resource::none; };
            const Pictures pictures{
                .scene = plan.required(imaging_sort_role_scene, any),
                .mask = plan.supplied(imaging_sort_role_mask, any),
                .shares = plan.supplied(imaging_sort_role_share, any),
                .motion = plan.supplied(imaging_sort_role_motion, plane(scheduling_format_any, 0U, 0U)),
                .outputs = {asked(imaging_sort_role_moves, plane(scheduling_format_rg32_float, request.width, request.height)), asked(imaging_sort_role_picture, any)}
            };
            const bool follows = sort.motion != nullptr;
            const imaging_sort_frame frame{
                .width = request.width,
                .height = request.height,
                .upright = std::abs(std::sin(sort.spans.angle)) > std::abs(std::cos(sort.spans.angle)) ? 1U : 0U,
                .follows = follows ? 1U : 0U,
                .first = 0U,
                .kept = sort.hold > 0.0F ? std::exp(-sort.interval / sort.hold) : 0.0F,
                .interval = sort.interval
            };
            const bool leveled = follows || sort.spans.margin > 0.0F || sort.hold > 0.0F || plan.wants(imaging_sort_role_levels) || plan.holds(imaging_sort_role_levels);
            const auto shuffled = [&] {
                const auto moves = plan.required(imaging_sort_role_moves, plane(scheduling_format_any, request.width, request.height));
                plan.update({.function = "imaging_sorted", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                    pictures.outputs[1],
                    {.resources = {pictures.scene, moves, pictures.shares}, .records = {Record{sort.spans}}},
                    scheduling_access_written);
            };
            const auto walked = [&](Resource levels) {
                const auto headings = headings_of(plan, sort, frame, pictures.motion);
                const auto taps = std::min(sort.spans.length != 0U ? sort.spans.length : std::uint32_t{sort_walk_taps}, std::uint32_t{sort_walk_taps});
                plan.update({.function = "imaging_sort_walk", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(taps)},
                    pictures.outputs,
                    {.resources = {pictures.scene, levels, headings, pictures.shares}, .records = {Record{sort.spans}}},
                    scheduling_access_written);
            };
            const auto made = [&] {
                const auto levels = leveled ? levels_of(plan, sort, frame, pictures) : Resource::none;
                follows ? walked(levels) : sort_lines(plan, sort, frame, pictures, levels);
            };
            plan.holds(imaging_sort_role_moves) ? shuffled() : made();
            return plan;
        });
}

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto imaging_sort_plan(const imaging_sort* sort, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*sort, *request); }, storage, size, refusal);
}
