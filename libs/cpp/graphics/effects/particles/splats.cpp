#include "splats.h"

#include <array>
#include <cstdint>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "sprites.h"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const effect_splats& splats, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("capacity", splats.capacity, 1.0, 0x1p28), within_limits(splats, splats.degree, splats.variance, splats.cut.count)).transform([&] {
        const auto bands = std::uint64_t{splats.degree} + 1U;
        Plan plan{request, effect_splats_role_sprites};
        const auto stated = plan.required(effect_splats_role_splats, buffer<effect_splat>(splats.capacity));
        const auto harmonics = plan.required(effect_splats_role_harmonics, buffer<std::array<_Float16, 3>>(bands * bands * splats.capacity));
        plan.update({.function = "effect_splat_sprites", .grid = {splats.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
            plan.result(effect_splats_role_sprites, buffer<effect_sprite>(splats.capacity)),
            {.resources = {stated, harmonics}, .records = {Record{splats}}},
            scheduling_access_written);
        return plan;
    });
}

}

SCHEDULING_PLAN(effect_splat_sprites, effect_splats, splats)

}
