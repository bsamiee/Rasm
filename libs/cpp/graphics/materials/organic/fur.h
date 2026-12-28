#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/textiles/yarn.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/relief.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fur_layers = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pelage {
    material_strands hairs MEANING("Hairs of the layer, thinned over their whole length by a taper of 1");
    material_fiber fiber;
    packed_float3 root COLOR("Color of the hairs where they leave the skin, linear Rec.709");
    packed_float3 tip COLOR("Color of their ends");
    float turning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place along a hair where one color gives way to the other");
    float softness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Length of that change over the length of a hair");
    packed_float3 band COLOR("Color of a band across the hairs, linear Rec.709");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that band, 0 for none");
    float band_place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of the band along a hair");
    float band_width PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Length of the band over the length of a hair");
    float shade PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between hairs") USUAL(0.05F, 0.4F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost by the hairs that lie lowest") USUAL(0.3F, 0.9F);
#ifdef __METAL_VERSION__
    auto color(const Strand_sample hair, const float seen) const -> float3;

    auto over(const Surface_state held, const Strand_guide lie, const float2 guide, const float width) const -> Surface_state;
#endif
} material_pelage;

typedef struct ROLE(substance, 0.15F) material_fur {
    material_pelage layers MEANING("Undercoat, then guard hairs over it")[material_fur_layers];
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the hairs run in from root to tip");
    float lock PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of a lock of hairs that run together, 0 for none") USUAL(0.003F, 0.05F);
    float clinging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far hairs draw together into the lock, over half its width");
    float flow PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a region the hairs run alike in, 0 for one direction") USUAL(0.05F, 0.5F);
    float sway PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of their direction between regions, as a slope") USUAL(0.0F, 0.6F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height a lock rises above the partings beside it") USUAL(0.0005F, 0.01F);
    uint32_t seed MEANING("Draw of the locks");
    STAGE
} material_fur;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HAIR]

inline auto material_pelage::color(const Strand_sample hair, const float seen) const -> float3 {
    const float place = 0.5F + 0.5F * hair.place.x;
    const float turned = seen > 0.0F ? metal::smoothstep(-0.5F, 0.5F, safe_div(place - turning, softness, metal::sign(place - turning))) : 0.0F;
    const float tone = seen * shade > 0.0F ? lognormal(shade, normal_quantile(unit_draws(pcg(uint3(hair.element, 1U, 0U))).x)) : 1.0F;
    const float3 body = metal::mix(float3(root), float3(tip), metal::mix(1.0F - turning, turned, seen));
    const auto striped = [&] {
        const float across = (place - band_place) / band_width;
        const auto mean = [&] { return metal::sqrt(M_PI_F) * band_width * (normal_survival(-M_SQRT2_F * band_place / band_width) - normal_survival(M_SQRT2_F * (1.0F - band_place) / band_width)); };
        return metal::mix(body, float3(band), banding * metal::mix(seen < 1.0F ? mean() : 0.0F, seen > 0.0F ? metal::exp(-across * across) : 0.0F, seen));
    };
    return (banding * band_width > 0.0F ? striped() : body) * metal::mix(1.0F, tone, seen);
}

inline auto material_pelage::over(const Surface_state held, const Strand_guide lie, const float2 guide, const float width) const -> Surface_state {
    const auto grown = [&] {
        const Strand_sample found = hairs.drawn<material_strand_tooled>(lie, fiber);
        const float seen = found.order > 0.0F ? noise_visibility(width / hairs.width) : 0.0F;
        const float2 tangent = seen > 0.0F ? found.direction(held.stock) : guide;
        const float2 way = metal::mix(guide, metal::copysign(1.0F, metal::dot(guide, tangent)) * tangent, seen);
        const float lit = 1.0F - hollow * (1.0F - found.coverage() * metal::mix(0.5F, found.order, seen));
        return laid_fibers(held, found, fiber, color(found, seen), way, lit).with<&Surface_state::element>(found.coverage() > 0.5F ? found.element : held.element);
    };
    return metal::min3(hairs.density, hairs.width, hairs.length) > 0.0F ? grown() : held;
}

// --- [PELAGE]

inline auto material_fur::operator()(const Surface_state held) const -> Surface_state {
    struct Lock {
        Strand_guide guide;
        Dual<2> rise;
    };

    const Strand_guide straight = straight_guide(held.stock, direction);
    const Strand_guide swayed = flow * sway > 0.0F ? straight.steered(undulation(held.stock, float3(flow), branch(seed, 1U)) * (sway * flow / math_tau)) : straight;
    const auto locked = [&]() -> Lock {
        const Dual<2> strayed = undulation(held.stock, float3(4.0F * lock), branch(seed, 2U));
        const Dual<2> phase = swayed.across * (1.0F / lock) + strayed;
        const Dual<2> seen = noise_visibility(length(gradient(phase.without_unresolved_variance())));
        const float sine = metal::sinpi(2.0F * phase.value);
        const float cosine = metal::cospi(2.0F * phase.value);
        const Dual<2> across = phase.mapped(sine, math_tau * cosine, -math_tau * math_tau * sine);
        const Dual<2> crown = phase.mapped(cosine, -math_tau * sine, -math_tau * math_tau * cosine);
        const Dual<2> beside = across * (clinging * lock * seen / math_tau);
        const Dual<2> rise = (1.0F - crown * seen) * (0.5F * loft) + hidden(phase, 0.125F * math_tau * math_tau * loft * loft, seen.value);
        return {swayed.steered(beside), rise};
    };
    const Lock coat = lock > 0.0F ? locked() : Lock{swayed, Dual<2>()};
    const float2 across = metric_relief(held.stock, coat.guide.across).slope;
    const float2 guide = safe_normalize(float2(across.y, -across.x));
    const float width = metal::length(coat.guide.across.slope);
    return fold(Steps<material_fur_layers>(), held.raised(coat.rise), [&](const uint index, const Surface_state before) { return layers[index].over(before, coat.guide, guide, width); });
}

#endif
