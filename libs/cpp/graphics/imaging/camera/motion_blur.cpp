#include "motion_blur.h"

#include <cstddef>
#include <expected>
#include <limits>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "motion_blur.hpp"
#include "motion_plan.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal_packed_float4x4 still_camera{.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_motion_blur_scene& scene) -> std::expected<void, scheduling_refusal> {
    constexpr auto unbounded = double{std::numeric_limits<float>::max()};
    const auto& blur = scene.blur;
    return within("blur.taps", blur.taps, 1.0, imaging_motion_blur_tap_limit)
        .and_then([&] { return within("blur.reach", blur.reach, 0.0, unbounded); })
        .and_then([&] { return within("blur.shutter.seconds", blur.shutter.seconds, 0.0, unbounded); })
        .and_then([&] { return within("blur.light", blur.light.x, 0.0, blur.light.y); })
        .and_then([&] { return within("blur.poses", blur.poses, 0.0, scene.poses != nullptr ? unbounded : 0.0); });
}

auto planned(const imaging_motion_blur_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene).transform([&] {
        Plan plan{request, imaging_motion_blur_role_picture};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const auto supplied = [&](imaging_motion_blur_role role) { return plan.supplied(role, any); };
        const auto tiles = imaging_motion_blur_tiles(scene.blur, request.width, request.height);
        const auto motion = plan.supplied(imaging_motion_blur_role_motion, any_size(any));
        const auto choices = motion != Resource::none ? motion_choices(plan, scene.blur.motion, tiles, motion) : Resource::none;
        plan.output({.function = "imaging_motion_blur_expose", .weight = static_cast<float>(scene.blur.taps)},
            as_role(imaging_motion_blur_role_picture, any),
            {.resources =
                    {plan.required(imaging_motion_blur_role_scene, any),
                        motion,
                        choices,
                        supplied(imaging_motion_blur_role_depth),
                        supplied(imaging_motion_blur_role_behind),
                        supplied(imaging_motion_blur_role_exposed)},
                .records = {Record{scene.blur}, scene.blur.poses > 0U ? Record{tiles, listed(scene.poses, scene.blur.poses)} : Record{tiles, still_camera}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_motion_blur_plan(const imaging_motion_blur_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scene, *request); }, storage, size, refusal);
}
