#include "ordering.h"

#include <cstdint>
#include <expected>
#include <limits>

#include "ordering.hxx"
#include "plan.h"
#include "plan.hxx"

namespace graphics::scheduling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const scheduling_index& index, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("buckets", index.buckets, 1.0, std::numeric_limits<std::uint32_t>::max() - 1.0).transform([&] {
        Plan plan{request, scheduling_index_role_sorted};
        const auto count = plan.supplied(scheduling_index_role_count, buffer(sizeof(std::uint32_t)));
        const auto unsorted = plan.required(scheduling_index_role_pairs, pairs(index.capacity));
        const auto ordered = indexed(plan, unsorted, index, count);
        plan.deliver(scheduling_index_role_starts, ordered.starts);
        plan.deliver(scheduling_index_role_sorted, ordered.sorted);
        return plan;
    });
}

auto planned(const scheduling_list& list, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, scheduling_list_role_ranks};
    const auto count = plan.supplied(scheduling_list_role_count, buffer(sizeof(std::uint32_t)));
    const auto links = plan.required(scheduling_list_role_links, buffer(std::uint64_t{list.capacity} * sizeof(std::uint32_t)));
    const auto groups = grouped(plan, list.capacity, scheduling_group_threads, count, 1U);
    const auto starts =
        plan.run(groups.over({.function = "scheduling_list_starts", .cut = scheduling_axis_flags_x}), ranks(list.capacity), counting({.resources = {links}, .reach = {Reach{}}}, list.capacity, count));
    plan.deliver(scheduling_list_role_ranks, ranked(plan, starts, list.capacity, groups, 1U, count));
    return plan;
}

auto planned(const scheduling_sort& sort, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("first", sort.first, 0.0, std::numeric_limits<decltype(sort.first)>::digits - 1.0)
        .and_then([&] { return within("last", sort.last, sort.first + 1.0, std::numeric_limits<decltype(sort.last)>::digits); })
        .transform([&] {
            Plan plan{request, scheduling_sort_role_sorted};
            const auto count = plan.supplied(scheduling_sort_role_count, buffer(sizeof(std::uint32_t)));
            const auto unsorted = plan.required(scheduling_sort_role_pairs, pairs(sort.capacity));
            plan.deliver(scheduling_sort_role_sorted, sorted(plan, unsorted, sort, count));
            return plan;
        });
}

auto planned(const scheduling_sum& sum, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, scheduling_sum_role_sums};
    const auto count = plan.supplied(scheduling_sum_role_count, buffer(sizeof(std::uint32_t)));
    const auto values = plan.required(scheduling_sum_role_values, buffer(std::uint64_t{sum.capacity} * sizeof(std::uint32_t)));
    const auto sums = summed(plan, values, sum.capacity, count, plan.result(scheduling_sum_role_sums, counts(sum.capacity)));
    plan.deliver(scheduling_sum_role_places, kept(plan, sums, sum.capacity, count));
    return plan;
}

}

SCHEDULING_PLAN(scheduling_index, scheduling_index, index)
SCHEDULING_PLAN(scheduling_list, scheduling_list, list)
SCHEDULING_PLAN(scheduling_sort, scheduling_sort, sort)
SCHEDULING_PLAN(scheduling_sum, scheduling_sum, sum)

}
