#pragma once

#include "granular.h"
#include "../../shading/primitives.h"
#include "../../shading/parameter.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_asphalt {
    material_bed mastic MEANING("Bitumen, filler and fine sand between the stones, and the swells the roller left");
    material_stones stones;
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Median thickness of the bitumen over a stone") USUAL(0.000006F, 0.00002F);
    float adhesion PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that thickness between stones") USUAL(0.2F, 1.0F);
    float stripping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stones bitumen never held to") USUAL(0.0F, 0.05F);
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth tires took off the highest faces, baring each stone that reached above it") USUAL(0.0F, 0.0005F);
    float tracking PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that wear between wheel paths and the rest");
    float track PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between places tires wear most") USUAL(0.3F, 2.0F);
    material_fractures cracks;
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_asphalt;

#ifdef __METAL_VERSION__

#include "../aggregates/packing.h"
#include "../structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_asphalt::operator()(const Surface_state held) const -> Surface_state {
    const auto paved = [&](const Surface_state ground) {
        const Dual<2> rough = mastic.grained(ground.stock);
        const Surface_state bound = mastic.formed(ground, rough);
        const Surface_state laid = stones.settled(bound, level_recess(stones.exposure.recess), rough * (mastic.relief * (1.0F - mastic.moisture)));
        const float4 draw = unit_draws(pcg(uint4(laid.element, seed, 1U, 0U)));
        const float traffic = wear * uneven(ground.stock.point, track, brownian, tracking, ground.stock.footprint(), branch(seed, 2U));
        const float amplitude = stones.face.amplitude;
        const auto rubbed = [&] {
            const float coated = film * lognormal(adhesion, normal_quantile(draw.x));
            return draw.y < stripping ? Dual<2>(1.0F) : coverage(bound.height - laid.height + (amplitude + coated - traffic));
        };
        const Dual<2> bare = laid.element != ground.element ? rubbed() : Dual<2>(metal::saturate(safe_div(traffic, 2.0F * amplitude)));
        return laid.replaced(bound.surface, 1.0F - bare, laid.constituent).with<&Surface_state::wear>(metal::max(laid.wear, bare.value));
    };
    const material_fractures set = cracks;
    return cracks.aperture > 0.0F ? fractured(set, held, paved) : paved(held);
}

#endif
