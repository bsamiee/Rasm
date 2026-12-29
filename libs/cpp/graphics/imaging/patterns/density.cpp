#include "density.h"

#include <cstdint>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::fields_of;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_density& density, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double pictures = std::numeric_limits<std::uint64_t>::digits - imaging_density_role_followed;
    const auto fields = fields_of(density.fields);
    const auto& [paint, cover, matter, frame, sun] = density.picture;
    return every(sized(request),
        supplies(request, imaging_density_role_colors, "colors"),
        within_limits(density.picture, paint.absorbed, paint.lit, paint.risen, paint.lean, cover, matter.bend_reach, matter.vortex_radius, matter.contrast, matter.bank),
        within("fields", fields.header.pictures, 0.0, pictures))
        .transform([&] {
            Plan plan{request, imaging_density_role_shown};
            const auto ramp = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
            plan.output({.function = "imaging_density_shown"},
                as_role(imaging_density_role_shown, plan.picture(scheduling_format_any)),
                {.resources = {ramp(imaging_density_role_colors), ramp(imaging_density_role_glow)},
                    .records = {Record{density.picture}, Record{density.canvas}, Record{fields}},
                    .constants = {fields.form(), fields.kinds()},
                    .handles = fields.handles(plan, imaging_density_role_followed, 2U),
                    .reach = {Reach{}, Reach{}}});
            return plan;
        });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_density, imaging_density, density)

}

#pragma clang assume_nonnull end
