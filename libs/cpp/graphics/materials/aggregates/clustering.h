#pragma once

#include "graphics/materials/slots.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_clustering {
    material_guide rich MEANING("Content at the middle of each body or mark over the stated one, by the value of a field. A field with no answer stated is read as a share up to 1, and no field at "
                                "all leaves the content even");
    packed_float3 reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between crowded places along x, y and z, 0 along an axis nothing changes on") USUAL(0.005F, 1.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Fall of the logarithm of their number from a crowded place to an average one, 0 for an even spread") USUAL(0.0F, 2.5F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of a piece's lean, size and kind with those around it");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto ceiling() const -> float;

    auto accepted(const float3 middle, const float breadth, const uint seed) const -> float;

    auto content(const Surface_location at, const uint seed) const -> Dual<2>;

private:
    auto crowds() const -> bool { return contrast > 0.0F && metal::any(float3(reach) > 0.0F); }

    auto guided() const -> bool { return rich.field != 0U || rich.response.knots.count > 0U; }

    auto richest() const -> float {
        const field_knot_rows knots = rich.response.knots;
        return fold(Steps<field_rows_limit>(knots.count), float(knots.count == 0U), [&](const uint index, const float held) { return metal::max(held, float4(knots.first[index].value).x); });
    }

    auto thinned(const Dual<2> standard) const -> Dual<2>;

    auto average() const -> float { return crowds() ? thinned({0.0F, float2(0.0F), metal::float2x2(0.0F), 1.0F}).value : 1.0F; }
#endif
} material_clustering;

static_assert(sizeof(material_clustering) == 96U && alignof(material_clustering) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_clustering::thinned(const Dual<2> standard) const -> Dual<2> {
    constexpr float sharpest = 0.05F;
    constexpr float densest = 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F;
    const float deviation = metal::max(metal::sqrt(standard.variance), sharpest);
    const float above = (1.0F - standard.value) / deviation;
    const float sparse = metal::exp(contrast * (standard.value - 1.0F + 0.5F * contrast * deviation * deviation)) * normal_survival(contrast * deviation - above);
    const float density = densest * metal::exp(-0.5F * above * above) / deviation;
    return standard.mapped(normal_survival(above) + sparse, contrast * sparse, contrast * (contrast * sparse - density));
}

inline auto material_clustering::ceiling() const -> float { return richest() / average(); }

inline auto material_clustering::accepted(const float3 middle, const float breadth, const uint seed) const -> float {
    const auto crowded = [&] {
        const float standard = gradient_noise(middle * safe_div(float3(1.0F), float3(reach)), seed) / noise_deviation;
        return metal::exp(contrast * metal::min(standard - 1.0F, 0.0F));
    };
    const float share = guided() ? metal::saturate(safe_div(rich.mean(middle.xy, metal::float2x2(breadth)), richest())) : 1.0F;
    return crowds() ? share * crowded() : share;
}

inline auto material_clustering::content(const Surface_location at, const uint seed) const -> Dual<2> {
    const auto crowded = [&] {
        const float3 rate = safe_div(float3(1.0F), float3(reach));
        const float4 wave = gradient_noise<float4>(at.point * rate, seed) / noise_deviation;
        const float seen = frequency_clamp((at * rate).footprint());
        return thinned({seen * wave.w, seen * at.differential(wave.xyz * rate), metal::float2x2(0.0F), 1.0F - seen * seen}) / average();
    };
    const Dual<2> share = guided() ? min(max(rich(at), 0.0F), richest()) : Dual<2>(1.0F);
    return crowds() ? share * crowded() : share;
}

#endif
