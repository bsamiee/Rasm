#include "morphology.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <numbers>
#include <ranges>
#include <span>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

#include "morphology.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::texels;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto swept(Plan& plan, Resource picture, const scheduling_resource& content, std::span<const imaging_extremum_line> lines, const scheduling_resource& output) -> Resource {
    const auto& [width, height, _] = content.extent;
    auto runs = scheduling::planes(content.format, width, height, 2U);
    runs.step = content.step;
    return std::ranges::fold_left(lines, picture, [&](Resource held, const imaging_extremum_line& line) {
        const bool level = line.down == 0;
        const auto steps = texels(std::abs(line.radius));
        const Reach reach{.across = line.across != 0 ? steps : std::uint16_t{}, .down = level ? std::uint16_t{} : steps};
        const Record record{line};
        const auto run = plan.run(
            {.function = "imaging_extremum_runs", .grid = {level ? 1U : width, level ? height : 1U, 2U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(level ? width : height)},
            runs,
            {.resources = {held}, .records = {record}, .reach = {Reach{}}});
        return plan.run({.function = "imaging_extremum"}, &line == &lines.back() ? output : content, {.resources = {held, run}, .records = {record}, .reach = {reach, reach}});
    });
}

auto shaped(Plan& plan, Resource picture, const imaging_extremum& extremum, const scheduling_resource& output) -> Resource {
    const auto octagon = extremum.shape == imaging_extremum_shape_octagon;
    const auto slant = octagon ? std::trunc(extremum.radius * (1.0F - 0.5F * std::numbers::sqrt2_v<float>)) : 0.0F;
    const auto side = extremum.radius - 2.0F * slant;
    const std::array lines{
        imaging_extremum_line{.radius = side, .across = 1},
        imaging_extremum_line{.radius = side, .down = 1},
        imaging_extremum_line{.radius = slant, .across = 1, .down = 1},
        imaging_extremum_line{.radius = slant, .across = -1, .down = 1}
    };
    const bool column = extremum.shape == imaging_extremum_shape_column;
    const auto count = column || extremum.shape == imaging_extremum_shape_row || side == 0.0F ? 1UZ : slant == 0.0F ? 2UZ : lines.size();
    const auto used = std::span{lines}.subspan(column ? 1UZ : 0UZ, count);
    const auto margin = 2U * static_cast<std::uint32_t>(std::abs(slant));
    auto content = plan.picture(scheduling_format_rgba32_float);
    const auto extent = [margin](std::uint32_t length) { return std::min<std::uint32_t>(length + margin, shading_grid_longest_side); };
    content.extent[0] = extent(content.extent[0]);
    content.extent[1] = extent(content.extent[1]);
    return swept(plan, picture, content, used, output);
}

auto planned(const imaging_extremum& extremum, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const bool tabled = extremum.shape == imaging_extremum_shape_table;
    const auto fewest = tabled ? 1.0 : 0.0;
    const auto longest = static_cast<double>(std::max(request.width, request.height));
    return every(scheduling::sized(request),
        supplies(request, imaging_extremum_role_picture, "picture"),
        within("radius", std::abs(extremum.radius), tabled ? least_normal : 0.0, tabled ? greatest_finite : longest),
        within("columns", extremum.columns, fewest, shading_grid_longest_side),
        within("rows", extremum.rows, fewest, shading_grid_longest_side),
        supplies(request, imaging_extremum_role_table, "table", tabled))
        .transform([&] {
            Plan plan{request, imaging_extremum_role_extreme};
            const auto any = plan.picture();
            const auto picture = plan.required(imaging_extremum_role_picture, any);
            const auto finished = as_role(imaging_extremum_role_extreme, any);
            const auto under_table = [&] {
                const auto table = plan.required(imaging_extremum_role_table, standing_whole(plane(scheduling_format_any, extremum.columns, extremum.rows)));
                const Reach reach{.across = static_cast<std::uint16_t>(extremum.columns / 2U), .down = static_cast<std::uint16_t>(extremum.rows / 2U)};
                const auto taps = extremum.columns * extremum.rows;
                const bool grouped = taps >= scheduling_group_threads;
                const auto threads = grouped ? std::uint32_t{scheduling_group_threads} : 0U;
                return plan.run({.function = "imaging_extremum_table",
                                    .unit = grouped ? scheduling_unit_groups : scheduling_unit_threads,
                                    .group = {threads, grouped, grouped},
                                    .weight = static_cast<float>(taps) / static_cast<float>(std::max(threads, 1U))},
                    finished,
                    {.resources = {picture, table}, .records = {Record{extremum.radius}}, .constants = {scheduling::constant(imaging_extremum_constant_group, grouped)}, .reach = {reach, Reach{}}});
            };
            plan.deliver(imaging_extremum_role_extreme, tabled ? under_table() : shaped(plan, picture, extremum, finished));
            return plan;
        });
}

}

auto extremum_within(Plan& plan, Resource picture, const scheduling_resource& content, const Window& window, const scheduling_resource& output) -> Resource {
    const std::array lines{imaging_extremum_line{.radius = window.across, .across = 1, .down = 0}, imaging_extremum_line{.radius = window.down, .across = 0, .down = 1}};
    const auto used = std::span{lines}.first(std::abs(window.down) > 0.0F ? lines.size() : 1UZ).subspan(std::abs(window.across) > 0.0F ? 0UZ : 1UZ);
    return swept(plan, picture, content, used, output);
}

SCHEDULING_PLAN(imaging_extremum, imaging_extremum, extremum)

}
