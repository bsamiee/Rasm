#include "contours.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

#include "chains.hxx"
#include "contours.hxx"
#include "paths.h"
#include "rows.hxx"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::buffer;
using scheduling::each_row;
using scheduling::every;
using scheduling::finite;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto mirrored(std::span<const float> levels, double period) -> std::expected<std::int32_t, scheduling_refusal> {
    const auto turns = std::floor(-double{levels.front()} / period);
    const auto under = [&](auto lies) {
        return static_cast<double>(std::ranges::partition_point(levels, [&](float level) { return lies(std::fma(turns, period, double{level}), 0.0); }) - levels.begin());
    };
    const auto count = std::ssize(levels);
    const auto mirror = 2 * turns * static_cast<double>(count) + under(std::less{}) + under(std::less_equal{});
    const auto paired = [&, slack = 1e-5 * period](float level, std::uint32_t row) {
        const auto other = ((static_cast<std::int64_t>(mirror) - row) % count + count) % count;
        return within("levels", std::remainder(double{level} + double{levels[static_cast<std::size_t>(other)]}, period), -slack, slack, row);
    };
    return within("levels", mirror, std::numeric_limits<std::int32_t>::min(), std::numeric_limits<std::int32_t>::max(), 1U).and_then([&] { return each_row(levels, paired); }).transform([&] {
        return static_cast<std::int32_t>(mirror);
    });
}

MEANING("Sum by which levels number their mirrors, 0 for a field without slopes") auto traceable(const vector_contours& contours, const scheduling_request& request, bool ruled)
    -> std::expected<std::int32_t, scheduling_refusal> {
    const auto levels = data::outcomes::borrowed(contours.levels, contours.level_count);
    return every(within("width", request.width, 2, shading_grid_longest_side),
        within("height", request.height, 2, shading_grid_longest_side),
        within_limits(contours),
        finite("frame", contours.frame),
        finite("channels", contours.channels),
        within("level_count", levels.size(), 1, vector_level_limit),
        within("period", contours.period, ruled ? least_normal : 0, greatest_finite))
        .and_then([&] {
            const auto first = double{levels.front()};
            const auto period = contours.period > 0.0F ? double{contours.period} : std::numeric_limits<double>::infinity();
            return each_row(levels, [&](float level, std::uint32_t row) {
                const auto value = double{level};
                const bool spans = std::abs(value) >= std::abs(first) ? value - period < first : value < first + period;
                const auto least = row > 1U ? double{std::nextafter(levels[row - 2U], std::numeric_limits<float>::infinity())} : -greatest_finite;
                return within("levels", value, least, spans ? greatest_finite : std::nextafter(first + period, first), row);
            });
        })
        .and_then([&] { return ruled ? mirrored(levels, double{contours.period}) : std::expected<std::int32_t, scheduling_refusal>{0}; });
}

// --- [PASSES]

auto crossed(const vector_contours& contours) -> std::uint32_t {
    constexpr auto pieces_per_pixel = 4 / std::numbers::pi;
    const auto& rows = contours.frame.rows;
    const auto pixel = std::sqrt(std::abs(double{rows[0].x} * double{rows[1].y} - double{rows[0].y} * double{rows[1].x}));
    return static_cast<std::uint32_t>(std::min(std::ceil(pieces_per_pixel * double{contours.least_loop} / std::max(pixel, least_normal)), double{vector_curve_limit}));
}

auto traced(Plan plan, const vector_contours& contours, const scheduling_request& request, std::int32_t mirror) -> Plan {
    const auto picture = plan.picture();
    const auto field = plan.required(vector_contours_role_field, picture);
    const auto slopes = plan.supplied(vector_contours_role_slopes, picture);
    const auto ruled = plan.holds(vector_contours_role_slopes);
    const auto levels = data::outcomes::borrowed(contours.levels, contours.level_count);
    const Field_view view{.frame = contours.frame, .channels = contours.channels, .period = contours.period, .smoothness = contours.smoothness, .level_count = contours.level_count, .mirror = mirror};
    const auto curves = contours.curve_capacity;
    const auto paths = contours.path_capacity;
    const auto curved = contours.smoothness > 0.0F ? 1U : 0U;
    const auto stride = curved != 0U ? 3U : 1U;
    const auto cells = (request.width - 1U) * (request.height - 1U);
    const auto over_cells = [&](const char* function) { return scheduling_pass{.function = function, .grid = {request.width - 1U, request.height - 1U, 1U}, .cut = scheduling_axis_flags_all}; };
    const std::vector<Record> records{Record{view}, Record{levels}};

    const auto sizes = plan.run(over_cells("vector_contour_sizes"), scheduling::counts(cells), {.resources = {field, slopes}, .records = records});
    const auto levels_per_cell = contours.period > 0.0F ? cell_most_levels : contours.level_count;
    const auto loose = Rows{plan, cells}.summed(sizes, curves, cell_edges * levels_per_cell);
    const auto pieces = plan.run(over_cells("vector_contour_pieces"),
        std::array{buffer<vector_curve>(curves), buffer<Chain_link>(curves), buffer<Contour_mark>(curves)},
        {.resources = {field, slopes, loose.count, loose.starts}, .records = records});
    const auto chains = chained(loose, pieces[1], paths, ruled, crossed(contours));
    const auto& rows = chains.rows;
    const auto closed = rows.run({.function = "vector_contour_closes"}, scheduling::counts(paths), {.resources = {chains.contours}});
    const auto closes = scheduling::summed(plan, closed, paths, rows.count);
    const std::array results{
        scheduling::as_role(vector_contours_role_paths, buffer<vector_path>(paths)),
        scheduling::as_role(vector_contours_role_verbs, buffer<vector_verb>(curves + 2U * std::uint64_t{paths})),
        scheduling::as_role(vector_contours_role_points, buffer<packed_float2>(std::uint64_t{stride} * curves + paths)),
        scheduling::as_role(vector_contours_role_levels, buffer<std::uint32_t>(paths))
    };
    loose.output({.function = "vector_contour_paths"}, results, {.resources = {chains.places, chains.contours, closes, pieces[0], pieces[2]}, .records = {Record{curved}}});
    plan.output({.function = "vector_contour_totals", .grid = {1U, 1U, 1U}},
        scheduling::as_role(vector_contours_role_counts, buffer<vector_contour_counts>()),
        {.resources = {loose.count, rows.count, chains.firsts, closes}, .records = {Record{curved}}});
    return plan;
}

auto planned(const vector_contours& contours, scheduling_request request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto results = (std::uint64_t{2U} << vector_contours_role_counts) - (std::uint64_t{1U} << vector_contours_role_paths);
    request.wanted = request.wanted != 0U ? request.wanted : results;
    Plan plan{request, vector_contours_role_counts};
    return traceable(contours, request, plan.holds(vector_contours_role_slopes)).transform([&](std::int32_t mirror) { return traced(std::move(plan), contours, request, mirror); });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(vector_contours, vector_contours, contours)

}

#pragma clang assume_nonnull end
