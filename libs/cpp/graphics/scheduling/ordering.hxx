#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <utility>
#include <vector>

#include "ordering.h"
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

constexpr auto counts(std::uint32_t capacity) -> scheduling_resource { return buffer((std::uint64_t{capacity} / 4U + 1U) * 4U * sizeof(std::uint32_t)); }

inline auto counting(Reads reads, std::uint32_t capacity, Resource count) -> Reads {
    const auto known = count == Resource::none;
    reads.resources.append_range(std::views::repeat(count, known ? 0 : 1));
    reads.records.insert_range(reads.records.begin(), std::views::repeat(Record{capacity}, known ? 1 : 0));
    return reads;
}

inline auto grouped(Plan& plan, std::uint32_t capacity, std::uint32_t size, Resource count) -> Groups {
    const auto counted = [&] {
        return plan.run({.function = "scheduling_groups", .grid = {1U, 1U, 1U}}, buffer(sizeof(scheduling_pass::grid)), counting({.records = {Record{size}}, .reach = {Reach{}}}, capacity, count));
    };
    return {.most = capacity / size + 1U, .counted = count == Resource::none ? Resource::none : counted()};
}

// --- [LISTS]

constexpr auto ranks(std::uint32_t capacity, std::uint32_t ways = 1U) -> scheduling_resource { return buffer(std::uint64_t{capacity} * ways * sizeof(scheduling_list_rank)); }

inline auto ranked(Plan& plan, Resource starts, std::uint32_t capacity, const Groups& groups, std::uint32_t ways = 1U, Resource count = Resource::none) -> Resource {
    const auto rounds = (static_cast<std::uint32_t>(std::bit_width(capacity - 1U)) + scheduling_rank_bits - 1U) / scheduling_rank_bits;
    return std::ranges::fold_left(std::views::indices(rounds), starts, [&](Resource held, std::uint32_t round) {
        return plan.run(groups.over({.function = "scheduling_list_ranks", .cut = scheduling_axis_flags_x}),
            ranks(capacity, ways),
            counting({.resources = {held}, .records = {Record{ways}, Record{1U << (round * scheduling_rank_bits)}}}, capacity, count));
    });
}

// --- [SUMS]

inline auto summed(Plan& plan, Resource values, std::uint32_t capacity, Resource count = Resource::none, Resource into = Resource::none) -> Resource {
    const auto groups = grouped(plan, capacity, scheduling_sum_block, count);
    const auto carried = [&] {
        const auto totals =
            plan.run(groups.over({.function = "scheduling_sum_reduce", .cut = scheduling_axis_flags_x}), counts(groups.most), counting({.resources = {values}, .reach = {Reach{}}}, capacity, count));
        return summed(plan, totals, groups.most, groups.counted);
    };
    const auto carries = groups.most > 1U ? carried() : plan.scratch(buffer(sizeof(std::uint32_t), true));
    const auto sums = into == Resource::none ? values : into;
    plan.update(groups.over({.function = "scheduling_sum_scan", .cut = scheduling_axis_flags_x}),
        sums,
        counting({.resources = {values, carries}, .reach = {Reach{}}}, capacity, count),
        scheduling_access_written);
    return sums;
}

inline auto kept(Plan& plan, Resource sums, std::uint32_t capacity, Resource count = Resource::none, Resource into = Resource::none) -> Resource {
    const auto places = into == Resource::none ? plan.scratch(counts(capacity)) : into;
    plan.update(grouped(plan, capacity, scheduling_group_threads, count).over({.function = "scheduling_kept", .cut = scheduling_axis_flags_x}),
        places,
        counting({.resources = {sums}, .reach = {Reach{}}}, capacity, count),
        scheduling_access_written);
    return places;
}

// --- [SORTING]

constexpr auto pairs(std::uint32_t capacity) -> scheduling_resource { return buffer(std::uint64_t{capacity} * 2U * sizeof(std::uint32_t)); }

inline auto sorted(Plan& plan, Resource unsorted, const scheduling_sort& sort, Resource count = Resource::none, Resource into = Resource::none) -> Resource {
    const auto groups = grouped(plan, sort.capacity, scheduling_sort_block, count);
    const auto last = (sort.last - sort.first - 1U) / scheduling_sort_digit_bits;
    return std::ranges::fold_left(std::views::indices(last + 1U), unsorted, [&](Resource held, std::uint32_t turn) {
        const auto reads = [&](std::vector<Resource> resources) {
            const auto shift = sort.first + turn * scheduling_sort_digit_bits;
            const auto bits = std::min(sort.last - shift, std::uint32_t{scheduling_sort_digit_bits});
            const scheduling_sort_round round{.shift = shift, .mask = (1U << bits) - 1U, .descending = sort.descending};
            return counting({.resources = std::move(resources), .records = {Record{round}}, .reach = {Reach{}}}, sort.capacity, count);
        };
        const auto offsets = plan.run(groups.over({.function = "scheduling_sort_count", .cut = scheduling_axis_flags_x}),
            buffer(std::uint64_t{groups.most + 1U} * scheduling_sort_digits * sizeof(std::uint32_t)),
            reads({held}));
        plan.update({.function = "scheduling_sort_offsets", .grid = {scheduling_sort_digits, 1U, 1U}, .unit = scheduling_unit_simdgroups, .cut = scheduling_axis_flags_x},
            offsets,
            counting({.reach = {Reach{}}}, sort.capacity, count));
        const auto next = turn == last && into != Resource::none ? into : plan.scratch(pairs(sort.capacity));
        plan.update(groups.over({.function = "scheduling_sort_scatter", .cut = scheduling_axis_flags_x}), next, reads({held, offsets}), scheduling_access_written);
        return next;
    });
}

// --- [BUCKETS]

constexpr auto bounds(std::uint32_t buckets) -> scheduling_resource { return buffer((std::uint64_t{buckets} + 1U) * sizeof(std::uint32_t)); }

inline auto indexed(Plan& plan, Resource unsorted, const scheduling_index& index, Resource count = Resource::none, Resource bounded = Resource::none, Resource into = Resource::none) -> Indexed {
    const auto last = static_cast<std::uint32_t>(std::bit_width(index.buckets));
    const auto ordered = sorted(plan, unsorted, {.capacity = index.capacity, .first = 0U, .last = last, .descending = 0U}, count, into);
    const auto starts = bounded == Resource::none ? plan.scratch(bounds(index.buckets)) : bounded;
    plan.update({.function = "scheduling_starts", .grid = {index.buckets + 1U, 1U, 1U}, .cut = scheduling_axis_flags_x},
        starts,
        counting({.resources = {ordered}, .reach = {Reach{}}}, index.capacity, count),
        scheduling_access_written);
    return {.starts = starts, .sorted = ordered};
}

}

#pragma clang assume_nonnull end
