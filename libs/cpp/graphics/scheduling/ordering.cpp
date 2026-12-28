#include "ordering.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>

#include "ordering.hpp"
#include "plan.h"
#include "plan.hpp"

namespace graphics::scheduling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const scheduling_index& index, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("buckets", index.buckets, 1.0, std::numeric_limits<std::uint32_t>::max() - 1.0).transform([&] {
        Plan plan{request, scheduling_index_role_sorted};
        const auto content = pairs(index.capacity);
        const auto count = plan.supplied(scheduling_index_role_count, buffer(sizeof(std::uint32_t)));
        const auto unsorted = plan.supplied(scheduling_index_role_pairs, content);
        const auto starts = plan.result(scheduling_index_role_starts, bounds(index.buckets));
        indexed(plan, unsorted, index, count, starts, plan.result(scheduling_index_role_sorted, content));
        return plan;
    });
}

auto planned(const scheduling_sort& sort, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("first", sort.first, 0.0, 31.0).and_then([&] { return within("last", sort.last, sort.first + 1.0, 32.0); }).transform([&] {
        Plan plan{request, scheduling_sort_role_sorted};
        const auto content = pairs(sort.capacity);
        const auto count = plan.supplied(scheduling_sort_role_count, buffer(sizeof(std::uint32_t)));
        const auto unsorted = plan.supplied(scheduling_sort_role_pairs, content);
        sorted(plan, unsorted, sort, count, plan.result(scheduling_sort_role_sorted, content));
        return plan;
    });
}

auto planned(const scheduling_sum& sum, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, scheduling_sum_role_sums};
    const auto content = counts(sum.capacity);
    const auto count = plan.supplied(scheduling_sum_role_count, buffer(sizeof(std::uint32_t)));
    const auto values = plan.supplied(scheduling_sum_role_values, content);
    const auto sums = summed(plan, values, sum.capacity, count, plan.result(scheduling_sum_role_sums, content));
    kept(plan, sums, sum.capacity, count, plan.result(scheduling_sum_role_places, content));
    return plan;
}

}

}

// --- [EXPORTS] -------------------------------------------------------------------------

extern "C" auto scheduling_index_plan(const scheduling_index* index, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::scheduling::planned(*index, *request); }, storage, size, refusal);
}

extern "C" auto scheduling_sort_plan(const scheduling_sort* sort, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::scheduling::planned(*sort, *request); }, storage, size, refusal);
}

extern "C" auto scheduling_sum_plan(const scheduling_sum* sum, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::scheduling::planned(*sum, *request); }, storage, size, refusal);
}
