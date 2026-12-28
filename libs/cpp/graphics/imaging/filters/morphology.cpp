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

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "morphology.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reaches(const imaging_extremum_line& line) -> bool { return std::abs(line.radius) > 0.0F; }

auto swept(Plan& plan, Resource picture, const scheduling_resource& content, const imaging_extremum_line& line, const scheduling_resource& output) -> Resource {
    const auto [width, height, _] = content.extent;
    const bool level = line.down == 0;
    const Record record{line};
    auto runs = content;
    runs.kind = scheduling_resource_kind_planes;
    runs.extent[2] = 2U;
    const auto held =
        plan.run({.function = "imaging_extremum_runs", .grid = {level ? 1U : width, level ? height : 1U, 2U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(level ? width : height)},
            runs,
            {.resources = {picture}, .records = {record}});
    return plan.run({.function = "imaging_extremum"}, output, {.resources = {picture, held}, .records = {record}});
}

auto swept(Plan& plan, Resource picture, const scheduling_resource& content, const std::vector<imaging_extremum_line>& lines, const scheduling_resource& output) -> Resource {
    return std::ranges::fold_left(
        std::views::indices(lines.size()), picture, [&](Resource held, std::size_t index) { return swept(plan, held, content, lines[index], index + 1UZ == lines.size() ? output : content); });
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
    }
    __builtin_verbose_trap("imaging", "An extremum has one of four shapes");
}

auto padded(scheduling_resource content, const std::vector<imaging_extremum_line>& lines) -> scheduling_resource {
    auto slants = lines
                  | std::views::filter([](const imaging_extremum_line& line) static { return line.across * line.down != 0; })
                  | std::views::transform([](const imaging_extremum_line& line) static { return static_cast<std::uint32_t>(std::abs(line.radius)); });
    const auto margin = std::ranges::fold_left(slants, 0U, [](std::uint32_t held, std::uint32_t slant) static { return std::max(held, slant); });
    content.extent[0] = std::min<std::uint32_t>(content.extent[0] + 2U * margin, extremum_longest_side);
    content.extent[1] = std::min<std::uint32_t>(content.extent[1] + 2U * margin, extremum_longest_side);
    return content;
}

auto planned(const imaging_extremum& extremum, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto longest = std::max(request.width, request.height);
    return within("radius", std::abs(extremum.radius), 0.0, longest).transform([&] {
        Plan plan{request, imaging_extremum_role_extreme};
        const auto any = plan.picture(scheduling_format_any);
        const auto picture = plan.required(imaging_extremum_role_picture, any);
        const auto lines = lines_of(extremum);
        const auto reaching = lines | std::views::filter(reaches) | std::ranges::to<std::vector>();
        swept(plan, picture, padded(plan.picture(scheduling_format_rgba32_float), lines), reaching.empty() ? std::vector{lines.front()} : reaching, as_role(imaging_extremum_role_extreme, any));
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
