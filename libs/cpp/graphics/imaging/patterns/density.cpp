#include "density.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::chain_of;
using scheduling::every;
using scheduling::Field_chain;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_density_picture& picture, const Field_chain& chain, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double pictures = std::numeric_limits<std::uint64_t>::digits - imaging_density_role_followed;
    const auto& [paint, cover, matter, frame, sun] = picture;
    return every(sized(request),
        supplies(request, imaging_density_role_colors, "colors"),
        within("picture.paint.absorbed", paint.absorbed, 0.0, 1.0),
        within("picture.paint.lit", paint.lit, 0.0, 1.0),
        within("picture.paint.risen", paint.risen, 0.0, 1.0),
        within("picture.paint.lean", paint.lean, -0.99F, 0.99F),
        within("picture.cover", cover, 0.0, 1.0),
        within("picture.matter.bend_reach", matter.bend_reach, 0.0, greatest_finite),
        within("picture.matter.vortex_radius", matter.vortex_radius, 0.0, greatest_finite),
        within("picture.matter.contrast", matter.contrast, 0.0, greatest_finite),
        within("picture.matter.bank", matter.bank, 0.0, greatest_finite),
        within("fields", chain.pictures, 0.0, pictures));
}

auto planned(const imaging_density& density, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto chain = chain_of(density.fields);
    return carried(density.picture, chain, request).transform([&] {
        Plan plan{request, imaging_density_role_shown};
        auto handles = chain.handles(plan, imaging_density_role_followed, 2U);
        const auto ramp = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
        const auto colors = ramp(imaging_density_role_colors);
        const auto glow = ramp(imaging_density_role_glow);
        plan.output({.function = "imaging_density_shown"},
            as_role(imaging_density_role_shown, plan.picture(scheduling_format_any)),
            {.resources = {colors, glow},
                .records = {Record{density.picture}, Record{density.canvas}, Record{chain.bytes}},
                .constants = {chain.form},
                .handles = std::move(handles),
                .reach = {Reach{}, Reach{}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_density_plan(const imaging_density* density, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*density, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
