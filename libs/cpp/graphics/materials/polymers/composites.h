#pragma once

#include "../coatings/films.h"
#include "../structure/strands.h"
#include "../textiles/weave.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_chips {
    material_strands chips MEANING("Bundles of parallel fibers pressed over one another");
    material_fiber fiber;
    simd_float4 color COLOR("Color of a mass of the fibers, linear Rec.709");
    simd_float4 resin COLOR("Color of the resin between bundles, linear Rec.709");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a bundle's slope against the face, which makes it flash alone") USUAL(0.0F, 0.1F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles") USUAL(0.0F, 0.3F);
    STAGE
} material_chips;

typedef struct ROLE(substance, 0.3F) material_composite {
    material_weave cloth MEANING("Woven reinforcement, a diameter of 0 for none");
    material_chips chopped MEANING("Chopped reinforcement, a density of 0 for none");
    material_coating resin;
    STAGE
} material_composite;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_chips::operator()(const Surface_state held) const -> Surface_state {
    constexpr float level = 0.05F;
    const Strand_sample sample = chips(straight_guide(held.stock, 0.0F));
    const float cover = metal::saturate(sample.coverage());
    const float3 draw = normal_quantile(unit_draws(pcg(uint3(sample.element, 1U, 0U))));
    const float2 way = safe_normalize(sample.tangent);
    const float3 normal = metal::normalize(float3(tilt * draw.xy, 1.0F));
    const Cloth_sample laid = Cloth_sample::lying(fiber, color.rgb * metal::exp(shade * draw.z), metal::normalize(float3(way, -metal::dot(way, normal.xy))), float4(normal, 0.0F), level, sample.element) * cover;
    auto matrix = held.surface;
    matrix.base = float4(resin.rgb, 1.0F);
    matrix.ior = fiber.ior;
    const Surface_state bundled = laid.over(held, 0.0F);
    return bundled.raised(sample.height).with<&Surface_state::surface>(roughened(phase_mixed(matrix, bundled.surface, cover), sample.spread, held.stock));
}

inline auto material_composite::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state woven = cloth.warp.yarn.diameter > 0.0F ? cloth(held) : held;
    return resin(chopped.chips.density > 0.0F ? chopped(woven) : woven);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

