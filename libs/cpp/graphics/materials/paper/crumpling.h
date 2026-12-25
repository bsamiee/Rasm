#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_crumpling_generations = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_crumpling {
    float size PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between the first and widest creases") USUAL(0.03F, 0.3F);
    float ratio PARAMETER(parameter_unit_one, 0.2F, 0.95F, "Distance between the creases of one crushing over that of the one before") USUAL(0.5F, 0.85F);
    uint32_t generations PARAMETER(parameter_unit_one, 0U, material_crumpling_generations, "Crushings, each folding the sheet as the ones before left it, 0 for a flat one");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope each crushing leaves in a facet once the sheet is opened again") USUAL(0.05F, 0.5F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that slope lost where a sheet is smoothed out, its creases staying");
    float spread PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Departure of the creases of one crushing from even distances") USUAL(0.3F, 0.8F);
    float radius PARAMETER(parameter_unit_meter, 0.00001F, 0.02F, "Radius a crease keeps") USUAL(0.0001F, 0.002F);
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the ridge the strained sheet keeps along a crease") USUAL(0.0F, 0.0002F);
    float cracking PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light the broken fibers or coating of a crease scatter over the sound sheet") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the crushing");
    STAGE
} material_crumpling;

#ifdef __METAL_VERSION__

#include "../../shading/dual.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/noise.h"
#include "../../shading/pigment.h"
#include "../structure/strands.h"

struct Crushed_sheet {
    Dual<2> across;
    Dual<2> along;
    Dual<2> rise = 0.0F;
    Dual<2> crease = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto whitened(const metal_surface_properties sound, const float broken) -> metal_surface_properties {
    const auto scattered = [&](const float4 color) { return broken > 0.0F ? float4(deep_reflectance(absorption_ratio(color.rgb), float3(1.0F + broken)), color.a) : color; };
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(sound, scattered(sound.base), scattered(sound.subsurface));
}

inline auto material_crumpling::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float footprint = at.footprint();
    const float bend = metal::max(radius, footprint);
    const float steepness = tilt * (1.0F - opening);
    const float spacing = 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));
    const auto crushed = [&](const uint generation, const Crushed_sheet sheet) -> Crushed_sheet {
        const uint field = branch(seed, generation);
        const float4 whole = unit_draws(pcg(uint4(field, 0U, 0U, 0U)));
        const float2 heading = bearing(math_golden_angle * float(generation) + whole.x);
        const float span = size * metal::powr(ratio, float(generation));
        const Dual<2> along = sheet.along * heading.x + sheet.across * heading.y;
        const Dual<2> across = sheet.across * heading.x - sheet.along * heading.y;
        const Dual<2> even = along * (1.0F / span) + whole.y;
        const float turn = math_tau * even.value;
        const Dual<2> place = even + even.mapped(metal::sin(turn), math_tau * metal::cos(turn), -math_tau * math_tau * metal::sin(turn)) * (spread / math_tau) + whole.z;
        const float cell = metal::floor(place.value);
        const Dual<2> middle = place - cell - 0.5F;
        const float round = bend / span;
        const Dual<2> bent = sqrt(middle * middle + round * round);
        const Dual<2> fallen = max(0.5F - bent, 0.0F);
        const float seen = noise_visibility(footprint / span);
        const float slope = steepness * normal_quantile(unit_draws(hashed(int4(int(cell), 0, 0, 0), field)).x);
        const Dual<2> nearest = min(abs(middle), 0.5F - abs(middle)) * (span / bend);
        const Dual<2> pinched = exp(-(nearest * nearest)) * (seen * radius / bend);
        const Dual<2> roof = fallen * (slope * span * seen);
        const Dual<2> lost(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, (1.0F - seen * seen) * steepness * steepness * spacing);
        return {across, bent * span, sheet.rise + roof + lost, max(sheet.crease, pinched)};
    };
    const Crushed_sheet flat{plane_axis(at, float2(0.0F, 1.0F)), plane_axis(at, float2(1.0F, 0.0F))};
    const Crushed_sheet sheet = fold(Steps<material_crumpling_generations>(generations), flat, crushed);
    return held.with<&Surface_state::surface, &Surface_state::wear>(whitened(held.surface, cracking * sheet.crease.value), metal::max(held.wear, sheet.crease.value))
        .raised(sheet.rise + sheet.crease * ridge);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_crumpling material_crumpling_crushed_paper = {.size = 0.11F, .ratio = 0.72F, .generations = 8U, .tilt = 0.24F, .spread = 0.75F, .radius = 0.0004F, .ridge = 0.00004F, .cracking = 0.08F, .seed = 1U};
PRESET material_crumpling material_crumpling_smoothed_paper = {.size = 0.11F, .ratio = 0.72F, .generations = 8U, .tilt = 0.24F, .opening = 0.75F, .spread = 0.75F, .radius = 0.0003F, .ridge = 0.00005F, .cracking = 0.12F, .seed = 1U};
PRESET material_crumpling material_crumpling_foil = {.size = 0.05F, .ratio = 0.68F, .generations = 10U, .tilt = 0.16F, .spread = 0.8F, .radius = 0.00012F, .ridge = 0.00001F, .seed = 2U};
