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

#include "chains.hpp"
#include "contours.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "paths.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::buffer;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Mirrored_levels {
    std::span<const float> levels;
    float period;

    auto numbered(std::int32_t number) const -> double {
        const auto count = static_cast<std::int32_t>(levels.size());
        const auto turns = (number > 0 ? number - 1 : number - count) / count;
        return double{levels[static_cast<std::size_t>(number - 1 - turns * count)]} + turns * double{period};
    }

    auto sum() const -> std::int32_t {
        const auto turns = std::floor(-levels.front() / period);
        const auto rest = -turns * period;
        const auto before = 2 * static_cast<std::int32_t>(turns) * static_cast<std::int32_t>(levels.size());
        return before + static_cast<std::int32_t>(std::ranges::upper_bound(levels, rest) - levels.begin()) + static_cast<std::int32_t>(std::ranges::lower_bound(levels, rest) - levels.begin());
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto ordered(std::span<const float> levels) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    const auto rising = [&](std::size_t index) {
        const auto least = index == 0U ? std::numeric_limits<float>::lowest() : std::nextafter(levels[index - 1U], std::numeric_limits<float>::infinity());
        return within("levels", levels[index], least, widest, static_cast<std::uint32_t>(index + 1U));
    };
    const auto places = std::views::indices(levels.size());
    const auto refused = std::ranges::find_if(places, [&](std::size_t index) { return !rising(index); });
    return refused == places.end() ? std::expected<void, scheduling_refusal>{} : rising(*refused);
}

auto mirrored(const Mirrored_levels& held) -> std::expected<void, scheduling_refusal> {
    const auto slack = 1e-5 * double{held.period};
    const auto sum = held.sum();
    const auto away = [&](std::size_t index) { return held.numbered(static_cast<std::int32_t>(index) + 1) + held.numbered(sum - static_cast<std::int32_t>(index)); };
    const auto places = std::views::indices(held.levels.size());
    const auto refused = std::ranges::find_if(places, [&](std::size_t index) { return std::abs(away(index)) > slack; });
    return refused == places.end() ? std::expected<void, scheduling_refusal>{} : within("levels", away(*refused), -slack, slack, static_cast<std::uint32_t>(*refused + 1U));
}

auto traceable(const vector_contours& contours, const scheduling_request& request, bool ruled) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    const auto levels = scheduling::listed(contours.levels, contours.level_count);
    return within("width", request.width, 2.0, grid_longest_side)
        .and_then([&] { return within("height", request.height, 2.0, grid_longest_side); })
        .and_then([&] { return within("level_count", contours.level_count, 1.0, vector_level_limit); })
        .and_then([&] { return within("smoothness", contours.smoothness, 0.0, 1.0); })
        .and_then([&] { return within("period", contours.period, ruled ? double{std::numeric_limits<float>::min()} : 0.0, widest); })
        .and_then([&] { return within("curve_capacity", contours.curve_capacity, 1.0, vector_curve_limit); })
        .and_then([&] { return within("least_loop", contours.least_loop, 0.0, widest); })
        .and_then([&] { return within("path_capacity", contours.path_capacity, 1.0, vector_curve_limit); })
        .and_then([&] { return ordered(levels); })
        .and_then([&] {
            const auto end = contours.period > 0.0F ? double{std::nextafter(levels.front() + contours.period, levels.front())} : widest;
            return within("levels", levels.back(), levels.front(), end, contours.level_count);
        })
        .and_then([&] { return ruled ? mirrored({.levels = levels, .period = contours.period}) : std::expected<void, scheduling_refusal>{}; });
}

// --- [PASSES]

auto crossed(const vector_contours& contours) -> std::uint32_t {
    constexpr auto pieces_per_pixel = 4 / std::numbers::pi;
    const auto& rows = contours.frame.rows;
    const auto pixel = std::sqrt(std::abs(double{rows[0].x} * double{rows[1].y} - double{rows[0].y} * double{rows[1].x}));
    return static_cast<std::uint32_t>(std::min(std::ceil(pieces_per_pixel * double{contours.least_loop} / std::max(pixel, double{std::numeric_limits<float>::min()})), double{vector_curve_limit}));
}

auto traced(Plan plan, const vector_contours& contours, const scheduling_request& request) -> Plan {
    const auto picture = plane(scheduling_format_any, request.width, request.height);
    const auto field = plan.required(vector_contours_role_field, picture);
    const auto slopes = plan.supplied(vector_contours_role_slopes, picture);
    const auto ruled = plan.holds(vector_contours_role_slopes);
    const auto levels = scheduling::listed(contours.levels, contours.level_count);
    const vector_field_view view{
        .frame = contours.frame,
        .channels = contours.channels,
        .period = contours.period,
        .smoothness = contours.smoothness,
        .level_count = contours.level_count,
        .mirror = ruled ? Mirrored_levels{.levels = levels, .period = contours.period}.sum() : 0,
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
        plan.scratch(buffer(std::uint64_t{curves} * sizeof(vector_link))),
        plan.scratch(buffer(std::uint64_t{curves} * sizeof(vector_contour_mark))),
        plan.scratch(buffer(sizeof(std::uint32_t), true))
    };
    const auto [drawn, links, marks, wrapped] = pieces;
    plan.update(over_cells("vector_contour_pieces"), pieces, {.resources = {field, slopes, firsts}, .records = records});
    const auto room =
        plan.run({.function = "vector_contour_held", .grid = {1U, 1U, 1U}}, buffer(sizeof(vector_contour_room)), {.resources = {firsts, wrapped}, .records = {Record{cells}, Record{curves}}});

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
    plan.run(scheduling::grouped(plan, curves, scheduling_group_threads, room).over({.function = "vector_contour_paths"}),
        results,
        scheduling::counting({.resources = {chains.places, chains.contours, closes, drawn, marks}, .records = {Record{curved}}}, curves, room));
    plan.run({.function = "vector_contour_totals", .grid = {1U, 1U, 1U}},
        scheduling::as_role(vector_contours_role_counts, buffer(sizeof(vector_contour_counts))),
        {.resources = {room, chains.starts, chains.firsts, closes, chains.count}, .records = {Record{curved}}});
    return plan;
}

auto planned(const vector_contours& contours, scheduling_request request) -> std::expected<Plan, scheduling_refusal> {
    constexpr std::array results{vector_contours_role_paths, vector_contours_role_verbs, vector_contours_role_points, vector_contours_role_levels, vector_contours_role_counts};
    const auto all =
        std::ranges::fold_left(results | std::views::transform([](vector_contours_role role) static { return std::uint64_t{1U} << std::to_underlying(role); }), std::uint64_t{0U}, std::bit_or{});
    request.wanted = request.wanted != 0U ? request.wanted : all;
    Plan plan{request, vector_contours_role_counts};
    return traceable(contours, request, plan.holds(vector_contours_role_slopes)).transform([&] { return traced(std::move(plan), contours, request); });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto vector_contours_plan(const vector_contours* contours, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::vector::planned(*contours, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
