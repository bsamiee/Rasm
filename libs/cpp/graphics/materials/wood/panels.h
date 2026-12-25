#pragma once

#include "../../shading/hash.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/packing.h"
#include "../cement/terrazzo.h"
#include "../stage.h"
#include "../structure/strands.h"
#include "log.h"
#include "surfaces.h"
#include "../structure/layering.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_strand_board {
    material_strands chips MEANING("Flakes pressed over one another, their length along the grain");
    material_log wood MEANING("Tree they were cut from");
    float slicing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a flake's face turns from the bark toward the rays");
    float distance PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Distance from the pith the flakes come from") USUAL(0.03F, 0.3F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flakes") USUAL(0.1F, 0.5F);
    packed_float3 resin COLOR("Color of the glue and dust between the flakes, linear Rec.709");
    float resin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that glue") USUAL(0.4F, 0.9F);
    STAGE
} material_strand_board;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_strand_board::operator()(const Surface_state held) const -> Surface_state {
    constexpr float stem_length = 8.0F;
    const Surface_location at = held.stock;
    const Strand_sample flake = chips(straight_guide(at, 0.0F));
    const float4 draw = unit_draws(pcg(uint4(flake.element, wood.seed, 0U, 0U)));
    const float2 along = safe_normalize(at.dx.xy * flake.tangent.x + at.dy.xy * flake.tangent.y);
    const float2 out = bearing(slicing * (2.0F * draw.x - 1.0F));
    const metal::float3x3 turned = metal::transpose(metal::float3x3(float3(along, 0.0F), float3(float2(-along.y, along.x) * out.x, out.y), float3(float2(along.y, -along.x) * out.y, out.x)));
    const Surface_location seated = turned * at;
    const Surface_location cut{seated.point + float3(stem_length * draw.y, 0.0F, distance * (0.5F + draw.z)), seated.dx, seated.dy};
    const Surface_state sliced = wood(held.with<&Surface_state::stock, &Surface_state::element>(cut, flake.element));
    const float3 toned = deep_reflectance(absorption_ratio(sliced.surface.base.rgb) * lognormal(shade, normal_quantile(draw.w)), float3(1.0F));
    const Surface_state chip = sliced.with<&Surface_state::surface, &Surface_state::stock>(with<&metal_surface_properties::base>(sliced.surface, float4(toned, 1.0F)), at);
    const Surface_state glued = chip.replaced(dielectric_surface(float3(resin), resin_roughness), 1.0F - metal::saturate(flake.coverage()), uint(material_wood_joint));
    return glued.with<&Surface_state::surface>(roughened(glued.surface, flake.spread, at)).raised(flake.height);
}

#endif
