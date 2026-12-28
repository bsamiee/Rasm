#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 2.0F) material_patching {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places where the first surface was cut out and filled with the second");
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those places along the road and across it, 0 for none") USUAL(0.5F, 10.0F);
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and breadth of a cut, a trench running on without an end where it is as long as the distance between them")
        USUAL(0.3F, 4.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the road");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 0.8F, "Largest turn of a cut from that direction") USUAL(0.0F, 0.1F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of a cut from a straight line") USUAL(0.0F, 0.01F);
    float rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height the filling stands over what it was cut into") USUAL(-0.012F, 0.012F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Breadth of the sealant wiped over the joint, 0 for none") USUAL(0.0F, 0.125F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of that sealant") USUAL(0.001F, 0.006F);
    material_constituent sealant;
    uint32_t seed SEED("Draw of the cuts");
    JOIN
} material_patching;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_patching::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const auto cut_out = [&] {
        const float2 ahead = bearing(direction);
        const Repeating_lattice lattice = repeating(metal::float2x2(ahead * spacing.x, float2(-ahead.y, ahead.x) * spacing.y), held.period);
        const Repeating_lines rows{lattice.stated, lattice.rows()};
        const bool endless = size.x >= spacing.x;
        const float2 room = 0.5F * metal::max(float2(spacing) - float2(size), 0.0F);
        const int2 corner = int2(metal::floor(lattice.inverse * held.site.point.xy - 0.5F));
        const Dual<2> outline = fold(Steps<4U>(), Dual<2>(INFINITY), [&](const uint index, const Dual<2>& nearest) {
            const int2 cell = corner + int2(int(index & 1U), int(index >> 1U));
            const float4 draw = unit_draws(endless ? int2(0, rows.wrapped(cell.y)) : lattice.wrapped(cell), seed);
            const auto beside = [&] {
                const float2 middle = lattice.cell * (float2(cell) + 0.5F) + rotation(ahead) * (room * (2.0F * draw.yz - 1.0F));
                const float2 along = bearing(direction + disorder * (2.0F * draw.w - 1.0F));
                const Dual<2> ends = abs(plane_axis(held.site, along) - metal::dot(middle, along)) - 0.5F * size.x;
                const Dual<2> sides = abs(plane_axis(held.site, float2(-along.y, along.x)) - wedge(along, middle)) - 0.5F * size.y;
                return min(nearest, max(ends, sides));
            };
            return draw.x < area.value ? beside() : nearest;
        });
        const Dual<2> strayed = wander > 0.0F ? rough(held.site, metal::max(size.x, size.y), brownian, branch(seed, 1U)) * wander : Dual<2>();
        const Dual<2> edge = outline + strayed;
        const Dual<2> sealed = band * thickness > 0.0F ? outline_coverage(edge, band) : Dual<2>();
        const Surface_state filled = covered(held, second.raised(rise), shape_coverage(edge));
        return filled.replaced(sealant.surface(), sealed, filled.constituent).raised(sealed * thickness);
    };
    return metal::min(spacing.x, spacing.y) * size.x * size.y > 0.0F ? cut_out() : held;
}

#endif
