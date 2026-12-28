#include "splats.h"

#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/viewport/view.h"
#include "sprites.h"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::unlimited;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const effect_splats& splats, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("capacity", splats.capacity, 1.0, 0x1p28),
        within("degree", splats.degree, 0.0, 3.0),
        within("variance", double{splats.variance}, 0.0, unlimited),
        within("cut.count", splats.cut.count, 0.0, viewport_section_most_planes))
        .transform([&] {
            constexpr auto coefficient = 3U * sizeof(std::uint16_t);
            const auto capacity = std::uint64_t{splats.capacity};
            const auto bands = std::uint64_t{splats.degree} + 1U;
            Plan plan{request, effect_splats_role_sprites};
            const auto stated = plan.required(effect_splats_role_splats, buffer(capacity * sizeof(effect_splat)));
            const auto harmonics = plan.required(effect_splats_role_harmonics, buffer(capacity * bands * bands * coefficient));
            plan.update({.function = "effect_splat_sprites", .grid = {splats.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
                plan.result(effect_splats_role_sprites, buffer(capacity * sizeof(effect_sprite))),
                {.resources = {stated, harmonics}, .records = {Record{splats}}},
                scheduling_access_written);
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_splat_sprites_plan(const effect_splats* splats, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*splats, *request); }, storage, size, refusal);
}
