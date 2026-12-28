#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "layering.h"
#include "relief.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_splitting {
    material_fracture_walls walls MEANING("Shape of the break across the layers, of no amplitude where the body is sawn");
    float riser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a layer its broken edge slopes over, 0 for steps cut square") USUAL(0.03F, 0.8F);
    material_contact contact MEANING("Contacts it parts along");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return walls.amplitude > 0.0F; }

    template <typename Read>
    auto split(const struct Strata_point sawn, const Surface_location at, const Read read, const uint field, const float3 origin = 0.0F) const -> struct Split_face;
#endif
} material_splitting;

#ifdef __METAL_VERSION__

struct Split_face {
    Strata_point under MEANING("Place in the layer a tread lies on, or in the broken edge between two");
    Dual<3> relief MEANING("Height of the face over the sawn plane");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
inline auto material_splitting::split(const Strata_point sawn, const Surface_location at, const Read read, const uint field, const float3 origin) const -> Split_face {
    constexpr float steepest = 0.35F;
    constexpr float skin = 0x1p-5F;
    const float3 outward = at.normal();
    const Dual<3> rough = broken_face(walls, at, field, origin);
    const Stratigraphy_sample met = read(sawn.raised(rough, outward));
    const Layer layer = contact == material_contact_bed ? met.bed : met.lamina;
    const float facing = metal::dot(outward, layer.normal);
    const float run = 1.0F - riser;
    const Dual<3> step = layer.thickness * layer.resolved * (1.0F / metal::max(metal::abs(facing), steepest));
    const Dual<3> passed = facing < 0.0F ? 1.0F - layer.place : layer.place;
    const Dual<3> tread = met.point.place().averaged(wave_form(run, 0.0F, riser), passed) * step * -run;
    const Dual<3> relief = rough + tread;
    return {sawn.raised(relief - step * skin, outward), relief};
}

#endif
