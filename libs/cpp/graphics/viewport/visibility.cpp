#include "visibility.h"

#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "view.h"
#include "view.hpp"

namespace graphics::viewport {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto occluded(const viewport_occlusion& occlusion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, viewport_occlusion_role_picture};
    const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
    const auto supplied = [&](viewport_occlusion_role role) { return plan.supplied(role, picture(scheduling_format_any)); };
    const auto asked = [&](viewport_occlusion_role role) { return plan.wants(role) ? plan.result(role, picture(scheduling_format_rgba16_float)) : Resource::none; };
    const auto [positions, normals, identities, depths] = surfaces(plan, request);
    const Record settings{occlusion};
    const auto searched = plan.result(viewport_occlusion_role_shares, picture(scheduling_format_rgba16_float));
    plan.add({.function = "viewport_occluded",
                 .grid = {request.width, request.height, 1U},
                 .cut = scheduling_axis_flags_all,
                 .weight = static_cast<float>(occlusion.occlusion.slices) * static_cast<float>(occlusion.occlusion.steps)},
        in_slots(plan,
            {{.resource = searched, .access = scheduling_access_written},
                {.resource = positions},
                {.resource = normals},
                {.resource = plan.wants(viewport_occlusion_role_bounced) ? supplied(viewport_occlusion_role_light) : Resource::none},
                {.resource = depths},
                {.resource = asked(viewport_occlusion_role_open), .access = scheduling_access_written},
                {.resource = asked(viewport_occlusion_role_bounced), .access = scheduling_access_written},
                {.resource = identities}}),
        {.records = {settings}});
    const auto shares = plan.holds(viewport_occlusion_role_shares) ? supplied(viewport_occlusion_role_shares) : searched;
    plan.output({.function = "viewport_occlusion_filtered"},
        as_role(viewport_occlusion_role_picture, picture(scheduling_format_any)),
        {.resources = {shares, positions, supplied(viewport_occlusion_role_scene), depths}, .records = {settings}});
    return plan;
}

auto shadowed(const viewport_shadow& shadow, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, viewport_shadow_role_picture};
    const auto picture = plane(scheduling_format_any, request.width, request.height);
    const auto [positions, normals, identities, depths] = surfaces(plan, request);
    plan.output({.function = "viewport_shadowed", .weight = static_cast<float>(shadow.samples) * static_cast<float>(shadow.contact.steps)},
        as_role(viewport_shadow_role_picture, picture),
        {.resources = {positions, plan.supplied(viewport_shadow_role_scene, picture), normals, depths, identities}, .records = {Record{shadow}}});
    return plan;
}

auto reflected(const viewport_reflection& reflection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, viewport_reflection_role_picture};
    const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
    const auto [positions, normals, identities, depths] = surfaces(plan, request);
    const auto distances = plan.run({.function = "viewport_distances"}, picture(scheduling_format_r32_float), {.resources = {positions, depths}, .records = {Record{reflection.camera}}});
    const auto nearest = imaging::leveled(plan, distances, picture(scheduling_format_r32_float), pyramid_level_slots, {.reduction = pyramid_reduction_least});
    const auto scene = plan.required(viewport_reflection_role_scene, picture(scheduling_format_any));
    const auto blurred =
        imaging::leveled(plan, scene, picture(scheduling_format_rgba16_float), reflection.roughness > 0.0F ? std::uint32_t{pyramid_level_slots} : 1U, {.reduction = pyramid_reduction_mean});
    plan.output({.function = "viewport_reflected", .weight = reflection.steps},
        as_role(viewport_reflection_role_picture, picture(scheduling_format_any)),
        {.resources = {positions, normals, nearest, blurred, depths, identities}, .records = {Record{reflection}}});
    return plan;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_occlusion_plan(const viewport_occlusion* occlusion, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::occluded(*occlusion, *request); }, storage, size, refusal);
}

extern "C" auto viewport_shadow_plan(const viewport_shadow* shadow, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::shadowed(*shadow, *request); }, storage, size, refusal);
}

extern "C" auto viewport_reflection_plan(const viewport_reflection* reflection, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::reflected(*reflection, *request); }, storage, size, refusal);
}
