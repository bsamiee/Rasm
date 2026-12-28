#include "motion_blur.h"

#include <cstddef>
#include <expected>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "motion_blur.hpp"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal_packed_float4x4 still_camera{.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_motion_blur_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& blur = scene.blur;
    return every(within("blur.taps", blur.taps, 1.0, imaging_motion_blur_tap_limit),
        within("blur.reach", blur.reach, 0.0, greatest_finite),
        within("blur.shutter.seconds", blur.shutter.seconds, 0.0, greatest_finite),
        within("blur.light", blur.light.x, 0.0, blur.light.y),
        within("blur.poses", blur.poses, 0.0, scene.poses != nullptr ? greatest_finite : 0.0));
}

auto planned(const imaging_motion_blur_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene).transform([&] {
        Plan plan{request, imaging_motion_blur_role_picture};
        const auto any = plan.picture(scheduling_format_any);
        const auto tiles = imaging_motion_blur_tiles(scene.blur, request.width, request.height);
        const auto motion = plan.supplied(imaging_motion_blur_role_motion, any_size(any));
        const auto choices = motion != Resource::none ? motion_choices(plan, scene.blur.motion, tiles, motion) : Resource::none;
        plan.output({.function = "imaging_motion_blur_expose", .weight = static_cast<float>(scene.blur.taps)},
            as_role(imaging_motion_blur_role_picture, any),
            {.resources =
                    {plan.required(imaging_motion_blur_role_scene, any),
                        motion,
                        choices,
                        plan.supplied(imaging_motion_blur_role_depth),
                        plan.supplied(imaging_motion_blur_role_behind),
                        plan.supplied(imaging_motion_blur_role_exposed)},
                .records = {Record{scene.blur}, scene.blur.poses > 0U ? Record{tiles, borrowed(scene.poses, scene.blur.poses)} : Record{tiles, still_camera}}});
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
