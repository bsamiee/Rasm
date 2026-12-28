#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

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
    float rupture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet opened where fibers split at a crease");
    uint32_t seed MEANING("Draw of the crushing");
    STAGE
} material_crumpling;

#ifdef __METAL_VERSION__

struct Crumple_relief {
    Dual<2> across;
    Dual<2> along;
    Dual<2> rise = 0.0F;
    Dual<2> crease = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shade_crease(const metal_surface_properties sheet, const float strain, const float split) -> metal_surface_properties {
    const auto scattered = [&](const float3 color) { return strain > 0.0F ? kubelka_munk_reflectance(kubelka_munk_ratio(color), float3(1.0F + strain)) : color; };
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::roughness, &metal_surface_properties::opacity>(sheet,
        float4(scattered(sheet.base.rgb), sheet.base.a),
        float4(scattered(sheet.subsurface.rgb), metal::mix(sheet.subsurface.a, 1.0F, split * sheet.thin_wall)),
        metal::mix(sheet.roughness, 1.0F, 1.0F - metal::exp(-strain)),
        sheet.opacity * (1.0F - split));
}

inline auto material_crumpling::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float footprint = at.footprint();
    const float bend = metal::max(radius, footprint);
    const float steepness = tilt * (1.0F - opening);
    const auto crushed = [&](const uint generation, const Crumple_relief sheet) -> Crumple_relief {
        const uint field = branch(seed, generation);
        const float4 whole = unit_draws(pcg(uint4(field, 0U, 0U, 0U)));
        const float2 heading = bearing(math_golden_angle * float(generation) + whole.x);
        const float span = size * metal::powr(ratio, float(generation));
        const Dual<2> along = sheet.along * heading.x + sheet.across * heading.y;
        const Dual<2> across = sheet.across * heading.x - sheet.along * heading.y;
        const Dual<2> even = along * (1.0F / span) + whole.y;
        const Dual<2> place = even + cospi(even * 2.0F - 0.5F) * (spread / math_tau) + whole.z;
        const float cell = metal::floor(place.value);
        const Dual<2> middle = place - cell - 0.5F;
        const float round = bend / span;
        const Dual<2> bent = sqrt(middle * middle + round * round);
        const Dual<2> fallen = max(0.5F - bent, 0.0F);
        const float seen = noise_visibility(footprint / span);
        const float slope = steepness * normal_quantile(unit_draws(hashed(int4(int(cell), 0, 0, 0), field)).x);
        const Crease_profile crease{radius, 0.5F * span};
        const Dual<2> pinched = crease(middle * span);
        const Dual<2> roof = fallen * (slope * span * seen);
        const Dual<2> lost = hidden(along, steepness * steepness, seen);
        return {across, bent * span, sheet.rise + roof + lost, max(sheet.crease, pinched)};
    };
    const Crumple_relief flat{plane_axis(at, float2(0.0F, 1.0F)), plane_axis(at, float2(1.0F, 0.0F))};
    const Crumple_relief sheet = fold(Steps<material_crumpling_generations>(generations), flat, crushed);
    return held.with<&Surface_state::surface, &Surface_state::wear>(shade_crease(held.surface, cracking * sheet.crease.value, rupture * sheet.crease.value), metal::max(held.wear, sheet.crease.value))
        .raised(sheet.rise + sheet.crease * ridge);
}

#endif
