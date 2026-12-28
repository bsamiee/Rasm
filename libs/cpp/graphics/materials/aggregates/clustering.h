#pragma once

#include "graphics/materials/slots.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_clustering {
    material_guide rich MEANING("Content at the middle of each body or mark over the stated one, by the value of a field. A field with no answer stated is read as a share up to 1, and no field at "
                                "all leaves the content even");
    packed_float3 reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between crowded places along x, y and z, 0 along an axis nothing changes on") USUAL(0.005F, 1.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Fall of the logarithm of their number from a crowded place to an average one, 0 for an even spread") USUAL(0.0F, 2.5F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of a piece's lean, size and kind with those around it");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto ceiling() const -> float;

    auto accepted(const Surface_location middle, const float breadth, const uint seed) const -> float;

    auto crowd(const Surface_location at, const uint seed) const -> struct Crowd;

    auto alike(const float own, const Surface_location middle, const uint seed) const -> float;

private:
    auto wave(const Surface_location at, const uint seed) const -> Dual<2> { return undulation(at, metal::select(float3(reach), float3(INFINITY), float3(reach) == 0.0F), seed); }

    auto crowds() const -> bool { return contrast > 0.0F && metal::any(float3(reach) > 0.0F); }

    auto guided() const -> bool { return rich.field != 0U || rich.response.knots.count > 0U; }

    auto richest() const -> float {
        const field_knot_rows knots = rich.response.knots;
        return fold(Steps<field_rows_limit>(knots.count), float(knots.count == 0U), [&](const uint index, const float held) { return metal::max(held, float4(knots.first[index].value).x); });
    }

    static auto fallen(const float contrast, const float standard, const float deviation) -> float {
        return metal::exp(contrast * (standard - 1.0F + 0.5F * contrast * deviation * deviation)) * normal_survival(contrast * deviation - (1.0F - standard) / deviation);
    }

    auto average() const -> float { return crowds() ? normal_survival(1.0F) + fallen(contrast, 0.0F, 1.0F) : 1.0F; }
#endif
} material_clustering;

static_assert(sizeof(material_clustering) == 96U && alignof(material_clustering) == 8U);

#ifdef __METAL_VERSION__

struct Even_content {
    auto operator()(const Surface_location) const -> Dual<2> { return 1.0F; }
};

struct Crowd {
    Dual<2> content MEANING("Mean content over the pixel, over the stated one");
    float crowded MEANING("Share of the pixel in crowded places") = 0.0F;
    float2 levels MEANING("Content in those places and in the rest") = 1.0F;
    float spread MEANING("Variance of the content in the rest over the square of its mean") = 0.0F;

    auto enriched(const Dual<2> share) const -> Crowd {
        const float varied = safe_div(share.variance, share.value * share.value);
        return {content * share.without_unresolved_variance(), crowded, levels * share.value, spread + varied + spread * varied};
    }

    template <typename T>
    auto missed(const T wanted, const float evenness = 0.0F) const {
        struct Chance {
            T none MEANING("Share of the pixel nothing covers where the stated content would lay this many over each other");
            T rate MEANING("Its fall as the logarithm of the content rises");
        };

        constexpr float even = 1.0e-3F;
        const auto chance = [&](const T laid, const float varied) -> Chance {
            const T reached = 1.0F + 2.0F * (1.0F - evenness) * metal::sqrt(laid * M_1_PI_F);
            const T uneven = evenness > 0.0F ? varied - 1.0F / (reached * reached) : T(varied);
            const T widened = metal::max(1.0F + laid * uneven, 0.0F);
            const T none = metal::select(metal::powr(widened, -1.0F / uneven), metal::exp(-laid), metal::abs(uneven) < even);
            return {none, safe_div(laid * none, widened)};
        };
        const Chance rest = chance(wanted * levels.y, spread);
        const Chance full = chance(wanted * levels.x, 0.0F);
        return Chance{metal::mix(rest.none, full.none, crowded), metal::mix(rest.rate, full.rate, crowded)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_clustering::ceiling() const -> float { return richest() / average(); }

inline auto material_clustering::accepted(const Surface_location middle, const float breadth, const uint seed) const -> float {
    const auto crowded = [&] { return metal::exp(contrast * metal::min(wave(middle, seed).value - 1.0F, 0.0F)); };
    const float share = guided() ? metal::saturate(safe_div(rich.mean(middle.point.xy, metal::float2x2(breadth)), richest())) : 1.0F;
    return crowds() ? share * crowded() : share;
}

inline auto material_clustering::crowd(const Surface_location at, const uint seed) const -> Crowd {
    const auto gathered = [&]() -> Crowd {
        constexpr float sharpest = 0.05F;
        const Dual<2> found = wave(at, seed);
        const float standard = found.value;
        const float deviation = metal::max(metal::sqrt(found.variance), sharpest);
        const float crowded = normal_survival((1.0F - standard) / deviation);
        const float open = 1.0F - crowded;
        const float sparse = fallen(contrast, standard, deviation);
        const float scale = 1.0F / average();
        const float square = safe_div(open * fallen(2.0F * contrast, standard, deviation), sparse * sparse, 1.0F);
        const Dual<2> content(scale * (crowded + sparse), found.slope * (scale * contrast * sparse));
        return {content, crowded, scale * float2(1.0F, safe_div(sparse, open)), metal::max(square - 1.0F, 0.0F)};
    };
    const Crowd around = crowds() ? gathered() : Crowd{1.0F};
    return guided() ? around.enriched(min(max(rich(at), 0.0F), richest())) : around;
}

inline auto material_clustering::alike(const float own, const Surface_location middle, const uint seed) const -> float {
    const auto shared = [&] { return normal_survival(-(likeness * wave(middle.widened(0.0F), seed).value + metal::sqrt(1.0F - likeness * likeness) * normal_quantile(own))); };
    return likeness > 0.0F && metal::any(float3(reach) > 0.0F) ? shared() : own;
}

#endif
