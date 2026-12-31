#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <iterator>
#include <numeric>
#include <optional>
#include <ranges>
#include <utility>

#include "ordering.h"
#include "plan.h"
#include "plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Groups {
    std::uint32_t most;
    Resource counted;

    auto over(scheduling_pass pass) const -> scheduling_pass {
        std::ranges::copy(std::array{most, 1U, 1U}, std::begin(pass.grid));
        pass.unit = scheduling_unit_groups;
        pass.counted = std::to_underlying(counted);
        return pass;
    }
};

struct Indexed {
    Resource starts;
    Resource sorted;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COUNTS]

constexpr auto counts(std::uint32_t capacity, bool zeroed = false) -> scheduling_resource {
    constexpr auto lanes = std::uint64_t{scheduling_sum_block / scheduling_group_threads};
    return buffer<std::uint32_t>((capacity / lanes + 1U) * lanes, zeroed);
}

inline auto bounded_count(Plan& plan, std::uint32_t role, std::uint32_t capacity) -> Resource {
    const auto count = plan.supplied(role, buffer<std::uint32_t>());
    return count == Resource::none ? Resource::none
                                   : plan.run({.function = "scheduling_bounded_count", .grid = {1U, 1U, 1U}}, buffer<std::uint32_t>(), {.resources = {count}, .records = {Record{capacity}}});
}

inline auto counting(Reads reads, std::uint32_t capacity, Resource count) -> Reads {
    count == Resource::none ? void(reads.records.emplace(reads.records.begin(), capacity)) : reads.resources.push_back(count);
    return reads;
}

inline auto grouped(Plan& plan, std::uint32_t capacity, std::uint32_t size, Resource count, std::uint32_t first = 0U) -> Groups {
    const auto most = std::saturating_add(1U, std::saturating_sub(capacity, first) / size);
    const auto counted = [&] {
        return plan.run(
            {.function = "scheduling_groups", .grid = {1U, 1U, 1U}}, buffer<decltype(scheduling_pass::grid)>(), {.resources = {count}, .records = {Record{size, first}}, .reach = {Reach{}}});
    };
    return {.most = most, .counted = count == Resource::none || most == 1U ? Resource::none : counted()};
}

// --- [LISTS]

constexpr auto ranks(std::uint32_t capacity, std::uint32_t ways = 1U) -> scheduling_resource { return buffer<scheduling_list_rank>(std::max<std::uint64_t>(capacity, 1U) * ways); }

inline auto ranked(Plan& plan, Resource starts, std::uint32_t capacity, const Groups& groups, std::uint32_t ways = 1U, Resource count = Resource::none) -> Resource {
    const auto bits = static_cast<std::uint32_t>(std::bit_width(std::saturating_sub(capacity, 1U)));
    return std::ranges::fold_left(std::views::indices(bits) | std::views::stride(scheduling_rank_bits), starts, [&](Resource held, std::uint32_t shift) {
        return plan.run(groups.over({.function = "scheduling_list_ranks", .cut = scheduling_axis_flags_x}),
            ranks(capacity, ways),
            counting({.resources = {held}, .records = {Record{ways}, Record{1U << shift}}, .reach = {Reach{}}}, capacity, count));
    });
}

// --- [SUMS]

inline auto summed(Plan& plan, Resource values, std::uint32_t capacity, Resource count = Resource::none, std::optional<scheduling_resource> sums = {}) -> Resource {
    const auto groups = grouped(plan, capacity, scheduling_sum_block, count);
    const auto carried = [&] {
        const auto totals =
            plan.run(groups.over({.function = "scheduling_sum_reduce", .cut = scheduling_axis_flags_x}), counts(groups.most), counting({.resources = {values}, .reach = {Reach{}}}, capacity, count));
        return summed(plan, totals, groups.most, groups.counted);
    };
    const auto carries = groups.most > 1U ? carried() : plan.scratch(buffer<std::uint32_t>(1U, true));
    return plan.run(groups.over({.function = "scheduling_sum_scan", .cut = scheduling_axis_flags_x}),
        sums.value_or(counts(capacity)),
        counting({.resources = {values, carries}, .reach = {Reach{}}}, capacity, count));
}

inline auto kept(Plan& plan, Resource sums, std::uint32_t capacity, Resource count = Resource::none) -> Resource {
    return plan.run(grouped(plan, capacity, scheduling_group_threads, count, 1U).over({.function = "scheduling_kept", .cut = scheduling_axis_flags_x}),
        buffer<std::uint32_t>(std::max(capacity, 1U)),
        counting({.resources = {sums}, .reach = {Reach{}}}, capacity, count));
}

// --- [SORTING]

constexpr auto pairs(std::uint32_t capacity) -> scheduling_resource { return buffer<std::array<std::uint32_t, 2>>(capacity); }

inline auto sorted(Plan& plan, Resource unsorted, const scheduling_sort& sort, Resource count = Resource::none) -> Resource {
    const auto groups = grouped(plan, sort.capacity, scheduling_sort_block, count, 1U);
    return std::ranges::fold_left(std::views::iota(sort.first, sort.last) | std::views::stride(scheduling_sort_digit_bits), unsorted, [&](Resource held, std::uint32_t shift) {
        const auto digits = 1U << std::min(sort.last - shift, std::uint32_t{scheduling_sort_digit_bits});
        const scheduling_sort_round round{.shift = shift, .mask = digits - 1U, .descending = sort.descending};
        const auto inputs = [&](Resource rows) { return counting({.resources = {held}, .records = {Record{round}}, .reach = {Reach{}}}, sort.capacity, rows); };
        const auto scanned = [&] {
            const auto offsets =
                plan.run(groups.over({.function = "scheduling_sort_count", .cut = scheduling_axis_flags_x}), buffer<std::uint32_t>(1U + std::uint64_t{groups.most} * digits), inputs(count));
            plan.update({.function = "scheduling_sort_offsets", .grid = {digits, 1U, 1U}, .unit = scheduling_unit_simdgroups, .cut = scheduling_axis_flags_x}, offsets);
            return offsets;
        };
        return plan.run(groups.over({.function = "scheduling_sort_scatter", .cut = scheduling_axis_flags_x}), pairs(std::max(sort.capacity, 1U)), inputs(groups.most == 1U ? count : scanned()));
    });
}

// --- [BUCKETS]

constexpr auto bounds(std::uint32_t count) -> scheduling_resource { return buffer<std::uint32_t>(std::uint64_t{count} + 1U); }

inline auto indexed(Plan& plan, Resource unsorted, const scheduling_index& index, Resource count = Resource::none) -> Indexed {
    const auto last = static_cast<std::uint32_t>(std::bit_width(index.buckets));
    const auto ordered = sorted(plan, unsorted, {.capacity = index.capacity, .first = 0U, .last = last, .descending = 0U}, count);
    const auto starts = plan.run({.function = "scheduling_starts", .grid = {index.buckets + 1U, 1U, 1U}, .cut = scheduling_axis_flags_x},
        bounds(index.buckets),
        counting({.resources = {ordered}, .reach = {Reach{}}}, index.capacity, count));
    return {.starts = starts, .sorted = ordered};
}

}

#pragma clang assume_nonnull end
