#pragma once

#include "fibers.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_hairs {
    material_strands strands MEANING("Loose fibers over the cloth");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a loose fiber, linear Rec.709");
    float paling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that color against the color of the cloth under it");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the farthest loose fiber stands at") USUAL(0.0F, 0.002F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cloth under fibers too fine to see one by one") USUAL(0.0F, 0.4F);
    float lie PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How flat those fibers lie, upright at 0") USUAL(0.3F, 0.8F);
    float curl PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Curvature a loose fiber winds through along its length") USUAL(300.0F, 2000.0F);
#ifdef __METAL_VERSION__
    template <uint Candidates = material_strand_tooled>
    auto brushed(const Surface_state held, const Dual<2> opacity) const -> struct Cloth_layer;
#endif
    STAGE
} material_hairs;

#ifdef __METAL_VERSION__

#include "cloth.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Candidates>
inline auto material_hairs::brushed(const Surface_state held, const Dual<2> opacity) const -> Cloth_layer {
    const float3 tint = metal::mix(held.surface.base.rgb, float3(color), paling);
    const auto loose = [&]() -> Cloth_layer {
        const material_strands curled = with<&material_strands::curvature_spread>(strands, metal::length(float2(curl, strands.curvature_spread)));
        const Strand_sample sample = curled.drawn<Candidates>(straight_guide(held.stock, 0.0F), fiber);
        const Dual<2> rise = lift * (1.0F - lie) * sample.loft;
        const auto laid = laid_fibers(held, with<&Strand_sample::height>(sample, sample.height + rise), fiber, tint, sample.direction(held.stock), 1.0F - fiber_horizon(rise.value, strands.length));
        return {laid, mix(opacity, 1.0F, sample.area())};
    };
    const Cloth_layer layer = strands.active() ? loose() : Cloth_layer{held, opacity};
    const Surface_state covered = layer.state;
    const auto fine = [&] {
        const float inherited = (1.0F - fuzz) * covered.surface.fuzz.a;
        const float share = fuzz / (inherited + fuzz);
        const float3 dyed = metal::mix(covered.surface.fuzz.rgb, tint, share);
        const float roughness = metal::mix(covered.surface.fuzz_roughness, lie, share);
        return covered.with<&Surface_state::surface>(with<&metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness>(covered.surface, float4(dyed, inherited + fuzz), roughness));
    };
    return {fuzz > 0.0F ? fine() : covered, layer.opacity};
}

inline auto material_hairs::operator()(const Surface_state held) const -> Surface_state { return brushed(held, held.surface.opacity).state; }

#endif
