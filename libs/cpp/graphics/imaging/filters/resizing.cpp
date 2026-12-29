#include "resizing.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/pixel_format.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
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

auto axis_of(const imaging_resizing& resizing, const scheduling_resource& output, std::uint32_t upright) -> Resized_axis {
    const auto turns = std::to_underlying(resizing.orientation);
    const auto transposed = turns >> 2U;
    const auto along = [upright](auto across, auto down) { return upright != 0U ? down : across; };
    const auto stored = [&](auto across, auto down) { return upright != transposed ? down : across; };
    const auto region = region_of(resizing.region, resizing.columns, resizing.rows);
    const auto first = stored(region.left, region.top);
    const auto count = static_cast<std::uint32_t>(stored(region.right, region.bottom) - first);
    const auto whole = along(resizing.whole.x, resizing.whole.y);
    const auto pixels = whole != 0U ? whole : std::span{output.extent}[upright];
    return {
        .shape = count > pixels   ? resizing.shrinking
                 : count < pixels ? resizing.growing
                                  : imaging_resampling{.filter = imaging_resampling_filter_box},
        .pixels = {.encoding = {.primaries = shading_color_primaries_rec709, .transfer = resizing.pixels.encoding.transfer}, .alpha = resizing.pixels.alpha},
        .beyond = stored(resizing.across, resizing.down),
        .upright = upright,
        .origin = along(resizing.origin.x, resizing.origin.y),
        .whole = pixels,
        .first = first,
        .texels = count,
        .mirrored = (turns + 1U - upright) >> 1U & 1U,
        .transposed = upright == 0U ? transposed : 0U
    };
}

auto read_along(const Resized_axis& axis, std::uint32_t pixels) -> std::array<std::int32_t, 2> {
    const auto breadth = static_cast<double>(axis.texels) / axis.whole;
    const auto reach = double{resampling_reach(axis.shape, static_cast<float>(breadth))} + 1.0;
    const auto first = axis.mirrored != 0U ? axis.whole - axis.origin - pixels : axis.origin;
    const auto low = std::floor((static_cast<double>(first) + 0.5) * breadth - reach);
    const auto high = std::floor((static_cast<double>(first) + pixels - 0.5) * breadth + reach) + 1.0;
    const auto most = static_cast<double>(axis.texels);
    const bool turns_over = (axis.beyond == shading_texture_wrap_periodic || axis.beyond == shading_texture_wrap_mirror) && (low < 0.0 || high > most);
    const auto start = turns_over ? 0.0 : std::clamp(low, 0.0, most - 1.0);
    const auto end = turns_over ? most : std::clamp(high, start + 1.0, most);
    return {axis.first + static_cast<std::int32_t>(start), axis.first + static_cast<std::int32_t>(end)};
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
            plan.deliver(imaging_resizing_role_resized, resized(plan, picture, resizing, as_role(imaging_resizing_role_resized, plan.picture(scheduling_format_any))));
            return plan;
        });
}

}

auto resized(Plan& plan, Resource picture, const imaging_resizing& resizing, const scheduling_resource& output) -> Resource {
    const std::array axes{axis_of(resizing, output, 0U), axis_of(resizing, output, 1U)};
    const auto sides = axes[0].transposed != 0U ? std::array{resizing.rows, resizing.columns} : std::array{resizing.columns, resizing.rows};
    const auto changes = [&](const Resized_axis& axis) {
        return axis.texels != axis.whole || sides[axis.upright] != std::span{output.extent}[axis.upright] || std::int64_t{axis.first} + axis.origin != 0 || axis.mirrored + axis.transposed != 0U;
    };
    const bool same = std::ranges::none_of(axes, changes);
    const auto steps = axes | std::views::take(same ? 1 : 2) | std::views::filter([&](const Resized_axis& axis) {
        return same ? output.source == scheduling_source_caller : changes(axis);
    }) | std::ranges::to<std::vector>();
    const bool colored = resizing.numbers == 0U && !same;
    const auto rows = plane(format_ceiling(output.format) > 0.0F ? scheduling_format_rgba16_float : scheduling_format_rgba32_float, output.extent[0], sides[1]);
    const auto between = output.step == scheduling::stands_whole ? scheduling::standing_whole(rows) : rows;
    return std::ranges::fold_left(steps, picture, [&](Resource held, const Resized_axis& axis) {
        const bool last = &axis == &steps.back();
        const auto breadth = static_cast<float>(axis.texels) / static_cast<float>(axis.whole);
        const auto reach = resampling_reach(axis.shape, breadth) + 1.0F;
        const auto pixels = texels(reach / breadth * static_cast<float>(std::max(output.step, 1U)));
        return plan.run({.function = "imaging_resize", .weight = 2.0F * reach},
            last ? output : between,
            {.resources = {held},
                .records = {Record{axis}},
                .constants =
                    {constant(resizing_constant_filter, axis.shape.filter),
                        constant(resizing_constant_reads_color, colored && &axis == &steps.front()),
                        constant(resizing_constant_writes_color, colored && last)},
                .reach = axis.mirrored + axis.transposed != 0U ? std::vector<Reach>{} : std::vector{axis.upright != 0U ? Reach{.down = pixels} : Reach{.across = pixels}}});
    });
}

// --- [INTERFACE]

extern "C" auto imaging_resizing_source(const imaging_resizing* resizing, std::uint32_t width, std::uint32_t height) noexcept -> shading_sample_region {
    const auto part = plane(scheduling_format_any, width, height);
    const auto across = axis_of(*resizing, part, 0U);
    const auto down = axis_of(*resizing, part, 1U);
    const auto held = [](std::array<std::int32_t, 2> read, std::uint32_t side) {
        const auto last = static_cast<std::int32_t>(side) - 1;
        const auto start = std::clamp(read[0], 0, last);
        return std::array{start, std::clamp(read[1], start + 1, last + 1)};
    };
    const bool transposed = across.transposed != 0U;
    const auto columns = held(transposed ? read_along(down, height) : read_along(across, width), resizing->columns);
    const auto rows = held(transposed ? read_along(across, width) : read_along(down, height), resizing->rows);
    return {.left = columns[0], .top = rows[0], .right = columns[1], .bottom = rows[1]};
}

extern "C" auto imaging_resizing_plan(const imaging_resizing* resizing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*resizing, *request); }, storage, size, refusal);
}

}
