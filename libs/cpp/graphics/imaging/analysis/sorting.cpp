#include "sorting.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <utility>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "sorting.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::everywhere;
using scheduling::memory;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texture;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto row_of(const imaging_row_sort& sort) -> Reach { return sort.channel == 0 ? Reach{} : Reach{.across = everywhere.across}; }

auto sorted_within_groups(Plan& plan, Resource table, Resource keys, const imaging_row_sort& sort, const scheduling_resource& content) -> Resource {
    const auto entries = std::bit_ceil(std::max(content.extent[0], 2U));
    const scheduling_pass pass{
        .function = "imaging_sort_rows",
        .grid = {1U, content.extent[1], 1U},
        .unit = scheduling_unit_groups,
        .group = {std::min(entries / 2U, 256U), 1U, 1U},
        .cut = scheduling_axis_flags_y,
        .weight = static_cast<float>(std::bit_width(entries) * std::bit_width(entries))
    };
    const auto sorted = plan.result(content);
    const auto read = [&](std::uint32_t slot, Resource held) {
        return scheduling_argument{
            .kind = scheduling_argument_kind_texture,
            .slot = slot,
            .resource = std::to_underlying(held),
            .access = scheduling_access_read,
            .reach = {static_cast<std::uint16_t>(row_of(sort).across + 1U), 1U}
        };
    };
    plan.add(pass, {texture(0U, sorted, scheduling_access_written), read(1U, table), read(2U, keys), memory(0U, std::uint64_t{entries} * 2U * sizeof(std::uint32_t))}, {.records = {Record{sort}}});
    return sorted;
}

auto sorted_across_groups(Plan& plan, Resource table, Resource keys, const imaging_row_sort& sort, const scheduling_resource& content) -> Resource {
    const auto count = content.extent[0] * content.extent[1];
    const std::array ranked{scheduling::pairs(count), scheduling::buffer(std::uint64_t{count} * sizeof(std::uint32_t))};
    const auto held = plan.run({.function = "imaging_row_ranks", .grid = {content.extent[1], 1U, 1U}, .unit = scheduling_unit_simdgroups, .weight = static_cast<float>(content.extent[0])},
        ranked,
        {.resources = {keys}, .records = {Record{sort}}, .reach = {row_of(sort)}});
    const auto by_key = scheduling::sorted(plan, held[0], {.capacity = count, .first = 0U, .last = 32U, .descending = 0U});
    plan.update({.function = "imaging_row_runs", .grid = {count, 1U, 1U}}, by_key, {.resources = {held[1]}, .reach = {Reach{}}});
    const auto by_run = scheduling::sorted(plan, by_key, {.capacity = count, .first = 0U, .last = static_cast<std::uint32_t>(std::bit_width(4U * count - 1U)), .descending = 0U});
    return plan.run({.function = "imaging_row_texels"}, content, {.resources = {table, by_run}, .reach = {row_of(sort)}});
}

// --- [PLANS]

auto planned(const imaging_row_sort& sort, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return scheduling::every(scheduling::sized(request), scheduling::supplies(request, imaging_row_sort_role_table, "table"), within_limits(sort)).transform([&] {
        Plan plan{request, imaging_row_sort_role_sorted};
        const auto content = plan.picture(scheduling_format_any);
        const auto table = plan.supplied(imaging_row_sort_role_table, content);
        const auto keys = plan.supplied(imaging_row_sort_role_keys, content);
        sorted_rows(plan, table, keys == Resource::none ? table : keys, sort, as_role(imaging_row_sort_role_sorted, content));
        return plan;
    });
}

}

auto sorted_rows(Plan& plan, Resource table, Resource keys, const imaging_row_sort& sort, const scheduling_resource& content) -> Resource {
    return (content.extent[0] <= std::uint32_t{imaging_sort_row_texels} ? sorted_within_groups : sorted_across_groups)(plan, table, keys, sort, content);
}

extern "C" auto imaging_row_sort_plan(const imaging_row_sort* sort, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*sort, *request); }, storage, size, refusal);
}

}
