#include "resizing.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/pixel_format.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "resizing.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::constant;
using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto axes_of(const imaging_resizing& resizing, const scheduling_resource& output) -> std::array<Resized_axis, 2> {
    const auto turns = std::to_underlying(resizing.orientation);
    const auto transposed = turns >> 2U;
    const auto region = region_of(resizing.region, resizing.columns, resizing.rows);
    const auto axis = [&](std::uint32_t upright, std::uint32_t origin, std::uint32_t whole) {
        const bool rows = upright != transposed;
        const auto first = rows ? region.top : region.left;
        const auto count = static_cast<std::uint32_t>(std::int64_t{rows ? region.bottom : region.right} - first);
        const auto pixels = whole != 0U ? whole : std::span{output.extent}[upright];
        return Resized_axis{
            .shape = count == pixels  ? imaging_resampling{.filter = imaging_resampling_filter_box}
                     : count > pixels ? resizing.shrinking
                                      : resizing.growing,
            .pixels = {.encoding = {.primaries = shading_color_primaries_rec709, .transfer = resizing.pixels.encoding.transfer}, .alpha = resizing.pixels.alpha},
            .beyond = rows ? resizing.down : resizing.across,
            .upright = upright,
            .origin = origin,
            .whole = pixels,
            .first = first,
            .texels = count,
            .mirrored = (turns + 1U - upright) >> 1U & 1U,
            .transposed = upright == 0U ? transposed : 0U
        };
    };
    return {axis(0U, resizing.origin.x, resizing.whole.x), axis(1U, resizing.origin.y, resizing.whole.y)};
}

auto read_along(const Resized_axis& axis, std::uint32_t pixels, std::uint32_t side) -> std::array<std::int32_t, 2> {
    const auto breadth = static_cast<double>(axis.texels) / axis.whole;
    const bool aligned = axis.texels == axis.whole && axis.first == 0 && axis.texels == side;
    const auto reach = aligned ? 0.0 : double{resampling_reach(axis.shape, static_cast<float>(breadth))} + 1.0;
    const auto first = axis.mirrored != 0U ? axis.whole - axis.origin - pixels : axis.origin;
    const auto low = std::floor((static_cast<double>(first) + 0.5) * breadth - reach);
    const auto high = std::floor((static_cast<double>(first) + pixels - 0.5) * breadth + reach) + 1.0;
    const auto most = static_cast<double>(axis.texels);
    const bool turns_over = (axis.beyond == shading_texture_wrap_periodic || axis.beyond == shading_texture_wrap_mirror) && (low < 0.0 || high > most);
    const auto start = turns_over ? 0.0 : std::clamp(low, 0.0, most - 1.0);
    const auto end = turns_over ? most : std::clamp(high, start + 1.0, most);
    const auto last = static_cast<double>(side);
    const auto from = std::clamp(axis.first + start, 0.0, last - 1.0);
    return {static_cast<std::int32_t>(from), static_cast<std::int32_t>(std::clamp(axis.first + end, from + 1.0, last))};
}

auto planned(const imaging_resizing& resizing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double longest = imaging_pixel_maximum_texture_side;
    constexpr double farthest = std::numeric_limits<std::int32_t>::max();
    const auto region = region_of(resizing.region, resizing.columns, resizing.rows);
    const auto shaped = [&](const imaging_resampling& shape) {
        return shape.filter == imaging_resampling_filter_lanczos ? within_limits(resizing, shape.lobes) : within_limits(resizing, shape.softness, shape.overshoot);
    };
    const auto lies = [](std::uint32_t whole, std::uint32_t drawn) { return whole != 0U ? static_cast<double>(whole) - drawn : 0.0; };
    return every(sized(request, longest),
        scheduling::supplies(request, imaging_resizing_role_picture, "picture"),
        within("columns", resizing.columns, 1.0, longest),
        within("rows", resizing.rows, 1.0, longest),
        within("region.right", region.right, region.left + 1.0, farthest),
        within("region.bottom", region.bottom, region.top + 1.0, farthest),
        within("origin.x", resizing.origin.x, 0.0, lies(resizing.whole.x, request.width)),
        within("origin.y", resizing.origin.y, 0.0, lies(resizing.whole.y, request.height)),
        shaped(resizing.shrinking),
        shaped(resizing.growing))
        .transform([&] {
            Plan plan{request, imaging_resizing_role_resized};
            const auto picture = plan.required(imaging_resizing_role_picture, plane(scheduling_format_any, resizing.columns, resizing.rows));
            plan.deliver(imaging_resizing_role_resized, resized(plan, picture, resizing, as_role(imaging_resizing_role_resized, plan.picture())));
            return plan;
        });
}

}

auto resized(Plan& plan, Resource picture, const imaging_resizing& resizing, const scheduling_resource& output) -> Resource {
    const auto axes = axes_of(resizing, output);
    const auto sides = axes[0].transposed != 0U ? std::array{resizing.rows, resizing.columns} : std::array{resizing.columns, resizing.rows};
    const auto changes = [&](const Resized_axis& axis) {
        return axis.texels != axis.whole || sides[axis.upright] != std::span{output.extent}[axis.upright] || std::int64_t{axis.first} + axis.origin != 0 || axis.mirrored + axis.transposed != 0U;
    };
    const bool across = changes(axes[0]);
    const bool down = changes(axes[1]);
    const bool copy = !across && !down && output.source == scheduling_source_caller;
    const bool colored = resizing.numbers == 0U && (across || down);
    const auto rows = plane(format_ceiling(output.format) > 0.0F ? scheduling_format_rgba16_float : scheduling_format_rgba32_float, output.extent[0], sides[1]);
    const auto between = output.step == scheduling::stands_whole ? scheduling::standing_whole(rows) : rows;
    const auto resized_along = [&](Resource held, const Resized_axis& axis) {
        const bool last = axis.upright != 0U || !down;
        const auto breadth = static_cast<float>(axis.texels) / static_cast<float>(axis.whole);
        const auto reach = resampling_reach(axis.shape, breadth) + 1.0F;
        const bool wraps = axis.beyond == shading_texture_wrap_periodic || axis.beyond == shading_texture_wrap_mirror;
        const auto pixels = texels(reach / breadth * static_cast<float>(std::max(output.step, 1U)));
        return plan.run({.function = "imaging_resize", .weight = 2.0F * reach},
            last ? output : between,
            {.resources = {held},
                .records = {Record{axis}},
                .constants =
                    {constant(resizing_constant_filter, axis.shape.filter),
                        constant(resizing_constant_reads_color, colored && held == picture),
                        constant(resizing_constant_writes_color, colored && last)},
                .reach = wraps || axis.mirrored + axis.transposed != 0U ? std::vector<Reach>{} : std::vector{axis.upright != 0U ? Reach{.down = pixels} : Reach{.across = pixels}}});
    };
    const auto first = across || copy ? resized_along(picture, axes[0]) : picture;
    return down ? resized_along(first, axes[1]) : first;
}

extern "C" auto imaging_resizing_source(const imaging_resizing* resizing, std::uint32_t width, std::uint32_t height) noexcept -> shading_sample_region {
    const auto [across, down] = axes_of(*resizing, plane(scheduling_format_any, width, height));
    const bool transposed = across.transposed != 0U;
    const auto x = read_along(across, width, transposed ? resizing->rows : resizing->columns);
    const auto y = read_along(down, height, transposed ? resizing->columns : resizing->rows);
    return transposed ? shading_sample_region{.left = y[0], .top = x[0], .right = y[1], .bottom = x[1]} : shading_sample_region{.left = x[0], .top = y[0], .right = x[1], .bottom = y[1]};
}

SCHEDULING_PLAN(imaging_resizing, imaging_resizing, resizing)

}
