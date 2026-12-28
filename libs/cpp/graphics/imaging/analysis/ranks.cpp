#include "ranks.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <tuple>
#include <vector>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "ranks.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANKS]

auto rising(const imaging_ranks& ranks) -> std::vector<imaging_ranks_share> {
    auto shares = std::views::enumerate(scheduling::listed(ranks.shares, ranks.count))
                  | std::views::transform([](const auto& row) static { return imaging_ranks_share{.share = std::get<1>(row), .column = static_cast<std::uint32_t>(std::get<0>(row))}; })
                  | std::ranges::to<std::vector>();
    std::ranges::stable_sort(shares, {}, &imaging_ranks_share::share);
    return shares;
}

auto planned(const imaging_ranks& ranks, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("count", static_cast<double>(ranks.count), 1.0, imaging_ranks_limit).transform([&] {
        Plan plan{request, imaging_ranks_role_table};
        const auto content = plane(scheduling_format_any, request.width, request.height);
        ranked(plan, plan.supplied(imaging_ranks_role_quantities, content), content, ranks, as_role(imaging_ranks_role_table, rank_table(ranks)));
        return plan;
    });
}

// --- [SCORES]

auto planned(const imaging_normal_scoring& scoring, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto longest = 32768.0;
    return within("width", request.width, 1.0, longest).and_then([&] { return within("height", request.height, 1.0, longest); }).transform([&] {
        Plan plan{request, imaging_normal_scores_role_scores};
        const auto count = request.width * request.height;
        const auto picture = plan.supplied(imaging_normal_scores_role_picture, plane(scheduling_format_any, request.width, request.height));
        const auto scores = plan.scratch(scheduling::buffer(std::uint64_t{count} * sizeof(packed_float4)));
        const scheduling_pass over_pixels{.function = "imaging_score_keys", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all};
        const std::array<packed_float3, 4> lanes{{{1.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 1.0F}, scoring.light}};
        std::ranges::for_each(std::views::enumerate(lanes), [&](const auto& row) {
            const auto& [lane, weights] = row;
            const Record record{imaging_scored_lane{.weights = weights, .lane = static_cast<std::uint32_t>(lane), .count = count}};
            const auto keys = plan.run(over_pixels, scheduling::pairs(count), {.resources = {picture}, .records = {record}});
            const auto pairs = scheduling::sorted(plan, keys, {.capacity = count, .first = 0U, .last = 32U, .descending = 0U});
            const auto starts = plan.run({.function = "imaging_score_runs", .grid = {count, 1U, 1U}}, scheduling::counts(count), {.resources = {pairs}});
            const auto runs = scheduling::summed(plan, starts, count);
            const auto firsts = scheduling::kept(plan, runs, count);
            plan.update({.function = "imaging_score_ranks", .grid = {count, 1U, 1U}}, scores, {.resources = {pairs, runs, firsts}, .records = {record}});
        });
        plan.output({.function = "imaging_score_picture"}, as_role(imaging_normal_scores_role_scores, plane(scheduling_format_any, request.width, request.height)), {.resources = {scores}});
        return plan;
    });
}

}

auto ranked(Plan& plan, Resource quantities, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table) -> Resource {
    constexpr auto key_bits = 32U;
    constexpr auto digit_bits = std::uint32_t{imaging_ranks_digit_bits};
    const auto count = static_cast<std::uint32_t>(ranks.count);
    const Record shares{rising(ranks)};
    const auto places = scheduling::buffer(std::uint64_t{count} * sizeof(imaging_ranks_found));
    const auto each_share = [count](const char* function) { return scheduling_pass{.function = function, .grid = {count, 1U, 1U}, .unit = scheduling_unit_simdgroups}; };
    const auto tallied = [&](const char* function, std::uint32_t bins, Resource found, const imaging_ranks_turn& turn) {
        const auto counts = plan.scratch(scheduling::buffer(std::uint64_t{count} * bins * sizeof(std::uint32_t), true));
        plan.update(
            {.function = function, .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all}, counts, {.resources = {quantities, found}, .records = {Record{turn}}});
        return counts;
    };
    const auto nothing = plan.scratch(scheduling::buffer(places.bytes, true));
    const auto found = std::ranges::fold_left(std::views::indices(key_bits / digit_bits), nothing, [&](Resource held, std::uint32_t digit) {
        const imaging_ranks_turn turn{.count = count, .shift = key_bits - digit_bits * (digit + 1U), .order = ranks.order};
        const auto counts = tallied("imaging_ranks_count", imaging_ranks_digits, held, turn);
        return plan.run(each_share("imaging_ranks_find"), places, {.resources = {counts, held}, .records = {Record{turn}, shares}});
    });
    const auto colors = [&] {
        const imaging_ranks_turn whole{.count = count, .shift = 0U, .order = ranks.order};
        const auto rows = tallied("imaging_ranks_rows", content.extent[1], found, whole);
        return plan.run(each_share("imaging_ranks_colors"), table, {.resources = {quantities, rows, found}, .records = {Record{whole}, shares}});
    };
    const auto values = [&] { return plan.run({.function = "imaging_ranks_values", .grid = {count, 1U, 1U}}, table, {.resources = {found}, .records = {shares}}); };
    return ranks.colors != 0U ? colors() : values();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_ranks_plan(const imaging_ranks* ranks, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*ranks, *request); }, storage, size, refusal);
}

extern "C" auto imaging_normal_scores_plan(const imaging_normal_scoring* scoring, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scoring, *request); }, storage, size, refusal);
}
