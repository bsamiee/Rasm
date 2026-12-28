#include "morphology.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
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

auto reaches(const imaging_extremum_line& line) -> bool { return std::abs(line.radius) > 0.0F; }

auto swept(Plan& plan, Resource picture, const scheduling_resource& content, const std::vector<imaging_extremum_line>& lines, const scheduling_resource& output) -> Resource {
    const auto& [width, height, _] = content.extent;
    auto runs = content;
    runs.kind = scheduling_resource_kind_planes;
    runs.extent[2] = 2U;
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

auto lines_of(const imaging_extremum& extremum) -> std::vector<imaging_extremum_line> {
    const auto slant = std::trunc(extremum.radius * (1.0F - 0.5F * std::numbers::sqrt2_v<float>));
    const auto side = extremum.radius - 2.0F * slant;
    const imaging_extremum_line across{.radius = extremum.radius, .across = 1, .down = 0};
    const imaging_extremum_line down{.radius = extremum.radius, .across = 0, .down = 1};
    switch (extremum.shape) {
    case imaging_extremum_shape_row:
        return {across};
    case imaging_extremum_shape_column:
        return {down};
    case imaging_extremum_shape_square:
        return {across, down};
    case imaging_extremum_shape_octagon:
        return {{.radius = side, .across = 1, .down = 0}, {.radius = side, .across = 0, .down = 1}, {.radius = slant, .across = 1, .down = 1}, {.radius = slant, .across = -1, .down = 1}};
    case imaging_extremum_shape_table:
        return {};
    }
    __builtin_verbose_trap("imaging", "An extremum has one of five shapes");
}

auto padded(scheduling_resource content, const std::vector<imaging_extremum_line>& lines) -> scheduling_resource {
    const auto beyond = [](const imaging_extremum_line& line) static { return line.across * line.down != 0 ? 2U * static_cast<std::uint32_t>(std::abs(line.radius)) : 0U; };
    const auto margin = std::ranges::max(lines | std::views::transform(beyond));
    content.extent[0] = std::min<std::uint32_t>(content.extent[0] + margin, imaging_extremum_longest_side);
    content.extent[1] = std::min<std::uint32_t>(content.extent[1] + margin, imaging_extremum_longest_side);
    return content;
}

auto planned(const imaging_extremum& extremum, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const bool tabled = extremum.shape == imaging_extremum_shape_table;
    const auto fewest = tabled ? 1.0 : 0.0;
    const auto longest = static_cast<double>(std::max(request.width, request.height));
    return every(within("radius", std::abs(extremum.radius), tabled ? least_normal : 0.0, tabled ? greatest_finite : longest),
        within("columns", extremum.columns, fewest, imaging_extremum_longest_side),
        within("rows", extremum.rows, fewest, imaging_extremum_longest_side),
        supplies(request, imaging_extremum_role_table, "table", tabled))
        .transform([&] {
            Plan plan{request, imaging_extremum_role_extreme};
            const auto any = plan.picture(scheduling_format_any);
            const auto picture = plan.required(imaging_extremum_role_picture, any);
            const auto finished = as_role(imaging_extremum_role_extreme, any);
            const auto in_lines = [&] {
                const auto lines = lines_of(extremum);
                const auto reaching = lines | std::views::filter(reaches) | std::ranges::to<std::vector>();
                return swept(plan, picture, padded(plan.picture(scheduling_format_rgba32_float), lines), reaching.empty() ? std::vector{lines.front()} : reaching, finished);
            };
            const auto under_table = [&] {
                const auto table = plan.required(imaging_extremum_role_table, standing_whole(plane(scheduling_format_any, extremum.columns, extremum.rows)));
                const Reach reach{.across = static_cast<std::uint16_t>(extremum.columns / 2U), .down = static_cast<std::uint16_t>(extremum.rows / 2U)};
                const auto taps = extremum.columns * extremum.rows;
                const auto pass = taps < scheduling_group_threads ? scheduling_pass{.function = "imaging_extremum_table", .weight = static_cast<float>(taps)}
                                                                  : scheduling_pass{
                                                                        .function = "imaging_extremum_group",
                                                                        .unit = scheduling_unit_groups,
                                                                        .group = {scheduling_group_threads, 1U, 1U},
                                                                        .weight = static_cast<float>(taps) / static_cast<float>(scheduling_group_threads)
                                                                    };
                return plan.run(pass, finished, {.resources = {picture, table}, .records = {Record{extremum.radius}}, .reach = {reach, Reach{}}});
            };
            plan.deliver(imaging_extremum_role_extreme, tabled ? under_table() : in_lines());
            return plan;
        });
}

}

auto extremum_within(Plan& plan, Resource picture, const scheduling_resource& content, const Window& window, const scheduling_resource& output) -> Resource {
    const std::array lines{imaging_extremum_line{.radius = window.across, .across = 1, .down = 0}, imaging_extremum_line{.radius = window.down, .across = 0, .down = 1}};
    return swept(plan, picture, content, lines | std::views::filter(reaches) | std::ranges::to<std::vector>(), output);
}

extern "C" auto imaging_extremum_plan(const imaging_extremum* extremum, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*extremum, *request); }, storage, size, refusal);
}

}
