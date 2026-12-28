#include "backgrounds.h"

#include <cstddef>
#include <expected>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::every;
using scheduling::Plan;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const effect_background_points_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [background, points, canvas] = scene;
    return every(canvas_fits(canvas, request, effect_background_points_role_followed, background.points),
        within_limits(background, background.falloff, background.points),
        within("points", background.points, 0.0, points == nullptr ? 0.0 : double{effect_background_most_points}))
        .transform([&] {
            Plan plan{request, effect_background_points_role_picture};
            draw_on(plan,
                canvas,
                request,
                {.picture = effect_background_points_role_picture, .scene = effect_background_points_role_scene, .followed = effect_background_points_role_followed},
                effect_backing_black,
                {.kernels = {.even = "effect_background_points", .varied = "effect_background_points_varied"}, .record = behind(background, std::as_bytes(borrowed(points, background.points)))});
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto effect_background_points_plan(const effect_background_points_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
