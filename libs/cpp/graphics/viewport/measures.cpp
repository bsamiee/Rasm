#include "measures.h"

#include <cstddef>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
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

auto planned(const viewport_measure& measure, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 9.0F;
    return within("reading", measure.reading, viewport_reading_angle, viewport_reading_curvature)
        .and_then([&] { return within("tolerance", double{measure.tolerance}, 0.0, endless); })
        .and_then([&] { return within("reach", double{measure.reach}, 0.0, endless); })
        .transform([&] {
            Plan plan{request, viewport_measure_role_picture};
            const auto picture = plane(scheduling_format_any, request.width, request.height);
            const auto [positions, normals, identities, depths] = surfaces(plan, request);
            plan.output({.function = "viewport_measured", .weight = measure.reading == viewport_reading_curvature ? around : 1.0F},
                as_role(viewport_measure_role_picture, picture),
                {.resources = {positions, normals, plan.supplied(viewport_measure_role_scene, picture), depths, identities}, .records = {Record{measure}}});
            return plan;
        });
}

auto planned(const viewport_lighting& lighting, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& light = lighting.light;
    return within("light.lamps", light.lamps, 0.0, lighting.lamps != nullptr ? double{metal_most_lamps} : 0.0)
        .and_then([&] { return within("light.ambient", double{light.ambient}, 0.0, endless); })
        .and_then([&] { return within("light.aspect", double{light.aspect}, 0.0, 1.0); })
        .transform([&] {
            Plan plan{request, viewport_light_role_picture};
            const auto [positions, normals, identities, depths] = surfaces(plan, request);
            plan.output({.function = "viewport_lit", .weight = 1.0F + static_cast<float>(light.lamps)},
                as_role(viewport_light_role_picture, plane(scheduling_format_any, request.width, request.height)),
                {.resources = {positions, normals, depths, identities}, .records = {Record{light}, light.lamps > 0U ? Record{listed(lighting.lamps, light.lamps)} : Record{metal_light{}}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_measure_plan(const viewport_measure* measure, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*measure, *request); }, storage, size, refusal);
}

extern "C" auto viewport_light_plan(const viewport_lighting* lighting, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*lighting, *request); }, storage, size, refusal);
}
