#include "fire.h"

#include <cstddef>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::effects {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const effect_flame_picture& flame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request),
        scheduling::supplies(request, effect_flame_picture_role_glow, "glow"),
        scheduling::within_limits(flame, flame.extinction, flame.slices),
        within("flame.width", flame.flame.width, least_normal, greatest_finite),
        within("flame.height", flame.flame.height, least_normal, greatest_finite))
        .transform([&] {
            Plan plan{request, effect_flame_picture_role_picture};
            const auto glow = plan.supplied(effect_flame_picture_role_glow, scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U)));
            plan.output({.function = "effect_flame_drawn", .weight = static_cast<float>(flame.slices)},
                scheduling::as_role(effect_flame_picture_role_picture, plan.picture(scheduling_format_any)),
                {.records = {Record{flame}}, .handles = {{.record = 0U, .offset = offsetof(effect_flame_picture, glow), .texture = glow}}, .reach = {scheduling::Reach{}}});
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto effect_flame_picture_plan(const effect_flame_picture* flame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*flame, *request); }, storage, size, refusal);
}

}
