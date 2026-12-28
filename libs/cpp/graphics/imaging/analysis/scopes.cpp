#include "scopes.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "measurement.h"
#include "measurement.hpp"
#include "scopes.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_scope_view& view, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& scope = view.drawing.scope;
    return within("mark_count", static_cast<double>(view.mark_count), 0.0, imaging_scope_most_marks)
        .and_then([&] { return within("drawing.scope.planes", scope.planes, 1.0, imaging_scope_planes); })
        .and_then([&] { return within("drawing.scope.columns", scope.columns, 1.0, imaging_scope_most_bins); })
        .and_then([&] { return within("drawing.scope.rows", scope.rows, 1.0, imaging_scope_most_bins); })
        .transform([&] {
            Plan plan{request, imaging_scope_role_drawing};
            const auto any = plane(scheduling_format_any, 0U, 0U);
            const auto counts = as_role(imaging_scope_role_tallies, tally_buffer(scope));
            const auto picture = plan.supplied(imaging_scope_role_picture, any);
            const auto selection = plan.supplied(imaging_scope_role_selection, any);
            const auto tallies = plan.holds(imaging_scope_role_tallies) ? plan.supplied(imaging_scope_role_tallies, counts) : tallied(plan, picture, selection, scope, view.region, counts);
            auto drawing = view.drawing;
            const auto [width, height] = region_extent(view.region);
            drawing.pixels = static_cast<float>(width) * static_cast<float>(height);
            drawn(plan, tallies, drawing, scheduling::listed(view.marks, view.mark_count), as_role(imaging_scope_role_drawing, plane(scheduling_format_rgba16_float, request.width, request.height)));
            return plan;
        });
}

}

auto tallied(Plan& plan, Resource picture, Resource selection, const imaging_scope& scope, const Sample_region& region, const scheduling_resource& tallies) -> Resource {
    const auto held = tallies.source == scheduling_source_caller ? plan.result(tallies.role, tallies) : plan.scratch(tallies);
    const auto read = [](std::uint32_t slot, Resource source) static {
        return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(source), .access = scheduling_access_read};
    };
    const auto [width, height] = region_extent(region);
    const auto [left, top] = region_extent({.left = 0, .top = 0, .right = region.left, .bottom = region.top});
    plan.add({.function = "imaging_scope_tally", .grid = {width, height, 1U}, .origin = {left, top, 0U}, .cut = scheduling_axis_flags_all},
        {read(0U, picture), read(1U, selection), {.kind = scheduling_argument_kind_buffer, .slot = 2U, .resource = std::to_underlying(held), .access = scheduling_access_updated}},
        {.records = {Record{scope}}});
    return held;
}

auto drawn(Plan& plan, Resource tallies, const imaging_scope_drawing& drawing, std::span<const imaging_scope_mark> marks, const scheduling_resource& content) -> Resource {
    const auto held = content.source == scheduling_source_caller ? plan.result(content.role, content) : plan.scratch(content);
    auto stated = drawing;
    stated.marks = static_cast<std::uint32_t>(marks.size());
    std::vector listed(std::from_range, marks);
    listed.resize(std::max(listed.size(), 1UZ));
    plan.add({.function = "imaging_scope_drawn", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(1UZ + marks.size())},
        {{.kind = scheduling_argument_kind_texture, .slot = 0U, .resource = std::to_underlying(held), .access = scheduling_access_written},
            {.kind = scheduling_argument_kind_buffer, .slot = 2U, .resource = std::to_underlying(tallies), .access = scheduling_access_read}},
        {.records = {Record{stated}, Record{listed}}});
    return held;
}

}

#pragma clang assume_nonnull end

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_scope_plan(const imaging_scope_view* view, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*view, *request); }, storage, size, refusal);
}
