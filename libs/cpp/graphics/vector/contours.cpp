#include "contours.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "chains.hpp"
#include "contours.hpp"
#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/limits.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/vectors.h"
#include "paths.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::buffer;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto mirror_of(std::span<const float> levels, double period) -> std::int32_t {
    const auto turns = std::floor(-double{levels.front()} / period);
    const auto under = [&](auto found) { return static_cast<std::int32_t>(found - levels.begin()); };
    const auto place = static_cast<float>(-turns * period);
    return 2 * static_cast<std::int32_t>(turns) * static_cast<std::int32_t>(levels.size()) + under(std::ranges::upper_bound(levels, place)) + under(std::ranges::lower_bound(levels, place));
}

auto mirrored(std::span<const float> levels, double period) -> std::expected<void, scheduling_refusal> {
    const auto count = std::ssize(levels);
    return each_row(levels, [&, slack = 1e-5 * period, mirror = mirror_of(levels, period)](float level, std::uint32_t row) {
        const auto other = ((std::ptrdiff_t{mirror} - row) % count + count) % count;
        return within("levels", std::remainder(double{level} + double{levels[static_cast<std::size_t>(other)]}, period), -slack, slack, row);
    });
}

auto traceable(const vector_contours& contours, const scheduling_request& request, bool ruled) -> std::expected<void, scheduling_refusal> {
    const auto levels = data::outcomes::borrowed(contours.levels, contours.level_count);
    return every(within("width", request.width, 2, shading_grid_longest_side),
        within("height", request.height, 2, shading_grid_longest_side),
        within_limits(contours),
        within("level_count", levels.size(), 1, vector_level_limit),
        within("period", contours.period, ruled ? least_normal : 0, greatest_finite))
        .and_then([&] {
            const auto end = contours.period > 0.0F ? double{std::nextafter(levels.front() + contours.period, levels.front())} : greatest_finite;
            return each_row(levels, [&](float level, std::uint32_t row) {
                return within("levels", level, row > 1U ? double{std::nextafter(levels[row - 2U], std::numeric_limits<float>::infinity())} : -greatest_finite, end, row);
            });
        })
        .and_then([&] { return ruled ? mirrored(levels, double{contours.period}) : std::expected<void, scheduling_refusal>{}; });
}

// --- [PASSES]

auto crossed(const vector_contours& contours) -> std::uint32_t {
    constexpr auto pieces_per_pixel = 4 / std::numbers::pi;
    const auto& rows = contours.frame.rows;
    const auto pixel = std::sqrt(std::abs(double{rows[0].x} * double{rows[1].y} - double{rows[0].y} * double{rows[1].x}));
    return static_cast<std::uint32_t>(std::min(std::ceil(pieces_per_pixel * double{contours.least_loop} / std::max(pixel, least_normal)), double{vector_curve_limit}));
}

auto traced(Plan plan, const vector_contours& contours, const scheduling_request& request) -> Plan {
    const auto picture = plane(scheduling_format_any, request.width, request.height);
    const auto field = plan.required(vector_contours_role_field, picture);
    const auto slopes = plan.supplied(vector_contours_role_slopes, picture);
    const auto ruled = plan.holds(vector_contours_role_slopes);
    const auto levels = data::outcomes::borrowed(contours.levels, contours.level_count);
    const Field_view view{
        .frame = contours.frame,
        .channels = contours.channels,
        .period = contours.period,
        .smoothness = contours.smoothness,
        .level_count = contours.level_count,
        .mirror = ruled ? mirror_of(levels, double{contours.period}) : 0,
        .capacity = contours.curve_capacity
    };
    const auto curves = contours.curve_capacity;
    const auto paths = contours.path_capacity;
    const auto curved = contours.smoothness > 0.0F ? 1U : 0U;
    const auto stride = curved != 0U ? 3U : 1U;
    const auto cells = (request.width - 1U) * (request.height - 1U);
    const auto over_cells = [&](const char* function) { return scheduling_pass{.function = function, .grid = {request.width - 1U, request.height - 1U, 1U}, .cut = scheduling_axis_flags_all}; };
    const std::vector<Record> records{Record{view}, Record{levels}};

    const auto sizes = plan.run(over_cells("vector_contour_sizes"), scheduling::counts(cells), {.resources = {field, slopes}, .records = records});
    const auto firsts = scheduling::summed(plan, sizes, cells);
    const std::array pieces{
        plan.scratch(buffer(std::uint64_t{curves} * sizeof(vector_curve))),
        plan.scratch(buffer(std::uint64_t{curves} * sizeof(Chain_link))),
        plan.scratch(buffer(std::uint64_t{curves} * sizeof(Contour_mark))),
        plan.scratch(buffer(sizeof(std::uint32_t), true))
    };
    const auto [drawn, links, marks, wrapped] = pieces;
    plan.update(over_cells("vector_contour_pieces"), pieces, {.resources = {field, slopes, firsts}, .records = records});
    const auto room = plan.run({.function = "vector_contour_held", .grid = {1U, 1U, 1U}}, buffer(sizeof(Contour_room)), {.resources = {firsts, wrapped}, .records = {Record{cells}, Record{curves}}});

    const auto chains = chained(plan, {.links = links, .count = room, .capacity = curves, .contours = paths, .least_loop = crossed(contours), .undirected = ruled});
    const auto closes = scheduling::summed(plan,
        plan.run(scheduling::grouped(plan, paths, scheduling_group_threads, chains.count).over({.function = "vector_contour_closes"}),
            scheduling::counts(paths),
            scheduling::counting({.resources = {chains.contours}}, paths, chains.count)),
        paths,
        chains.count);
    const std::array results{
        scheduling::as_role(vector_contours_role_paths, buffer(std::uint64_t{paths} * sizeof(vector_path))),
        scheduling::as_role(vector_contours_role_verbs, buffer((std::uint64_t{curves} + 2U * std::uint64_t{paths}) * sizeof(vector_verb))),
        scheduling::as_role(vector_contours_role_points, buffer((std::uint64_t{stride} * curves + paths) * sizeof(packed_float2))),
        scheduling::as_role(vector_contours_role_levels, buffer(std::uint64_t{paths} * sizeof(std::uint32_t)))
    };
    plan.output(scheduling::grouped(plan, curves, scheduling_group_threads, room).over({.function = "vector_contour_paths"}),
        results,
        scheduling::counting({.resources = {chains.places, chains.contours, closes, drawn, marks}, .records = {Record{curved}}}, curves, room));
    plan.output({.function = "vector_contour_totals", .grid = {1U, 1U, 1U}},
        scheduling::as_role(vector_contours_role_counts, buffer(sizeof(vector_contour_counts))),
        {.resources = {room, chains.starts, chains.firsts, closes, chains.count}, .records = {Record{curved}}});
    return plan;
}

auto planned(const vector_contours& contours, scheduling_request request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto results = (std::uint64_t{2U} << vector_contours_role_counts) - (std::uint64_t{1U} << vector_contours_role_paths);
    request.wanted = request.wanted != 0U ? request.wanted : results;
    Plan plan{request, vector_contours_role_counts};
    return traceable(contours, request, plan.holds(vector_contours_role_slopes)).transform([&] { return traced(std::move(plan), contours, request); });
}

}

// --- [INTERFACE]

extern "C" auto vector_contours_plan(const vector_contours* contours, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*contours, *request); }, storage, size, refusal);
}

}

#pragma clang assume_nonnull end
