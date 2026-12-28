#include "marks.h"

#include <cstddef>
#include <expected>
#include <limits>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "sections.h"
#include "view.hpp"

namespace graphics::viewport {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

constexpr auto endless = std::numeric_limits<double>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const viewport_marking& marking) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    const auto& marks = marking.marks;
    return within("marks.count", marks.count, 1.0, viewport_most_marks)
        .and_then([&] { return within("marks.unit", double{marks.unit}, least, endless); })
        .and_then([&] { return within("marks.least", double{marks.least}, 0.0, endless); })
        .and_then([&] { return within("marks.growth", double{marks.growth}, 2.0, endless); })
        .and_then([&] { return within("marks.steps", double{marks.steps}, 0.0, endless); })
        .and_then([&] { return within("marks.aspect", double{marks.aspect}, 0.0, 1.0); })
        .and_then([&] { return within("marks.gamma", double{marks.gamma}, least, endless); })
        .and_then([&] { return within("cut_count", marking.cuts != nullptr ? marking.cut_count : 0U, marks.paper == viewport_paper_cut ? 1.0 : 0.0, viewport_section_most_planes); });
}

auto records_of(const viewport_marking& marking) -> std::vector<Record> {
    return {
        Record{marking.marks},
        Record{listed(marking.rows, marking.marks.count)},
        marking.cuts != nullptr && marking.cut_count > 0U ? Record{listed(marking.cuts, marking.cut_count)} : Record{marking.marks.frame}
    };
}

auto planned(const viewport_marking& marking, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(marking).transform([&] {
        Plan plan{request, viewport_mark_role_picture};
        const auto picture = plane(scheduling_format_any, request.width, request.height);
        const auto [positions, normals, identities, depths] = surfaces(plan, request);
        plan.output({.function = "viewport_marked", .weight = 1.0F + static_cast<float>(marking.marks.count)},
            as_role(viewport_mark_role_picture, picture),
            {.resources = {positions, plan.supplied(viewport_mark_role_tone, picture), normals, identities, depths}, .records = records_of(marking)});
        return plan;
    });
}

auto gridded(const viewport_marking& marking, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(marking).transform([&] {
        Plan plan{request, viewport_mark_role_picture};
        const auto surface = surfaces(plan, request);
        plan.output({.function = "viewport_plane_marked", .weight = 1.0F + static_cast<float>(marking.marks.count)},
            as_role(viewport_mark_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {surface.positions, surface.depths}, .records = {Record{marking.marks}, Record{listed(marking.rows, marking.marks.count)}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_mark_plan(const viewport_marking* marking, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*marking, *request); }, storage, size, refusal);
}

extern "C" auto viewport_grid_plan(const viewport_marking* marking, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::gridded(*marking, *request); }, storage, size, refusal);
}
