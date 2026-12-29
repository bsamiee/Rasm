#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) SUBJECT(pattern) material_embedded_fibers {
    material_strands strands MEANING("Straw, chaff, hair or bast in a mix, their density the mean number lying at its face");
    packed_float3 color COLOR("Color of a fresh fiber, linear Rec.709");
    packed_float3 aged COLOR("Color sun, rain or fire turned it, linear Rec.709");
    float aging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of that change");
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between fibers") USUAL(0.05F, 0.4F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a fiber") USUAL(0.4F, 0.8F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fibers at a fresh face that its paste hides") USUAL(0.3F, 0.9F);
    float shed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bared fibers that rotted or fell out and left their print") USUAL(0.0F, 0.6F);
    float tie PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How much longer they hold a flake that has cracked, as the logarithm of time. Flakes they tie stay up past a broken edge") USUAL(0.0F, 1.5F);
#ifdef __METAL_VERSION__
    auto grip() const -> float { return strands.active() ? 0.5F * strands.length * -expm1(-tie) : 0.0F; }

    auto bared(const Surface_state& held, const Strand_guide path, const Dual<2> depth) const -> Surface_state;
    auto spanning(const Surface_state& held, const Strand_guide path, const Dual<2> inside, const Dual<2> level) const -> Surface_state;
#endif
    STAGE
#ifdef __METAL_VERSION__

private:
    template <typename Open>
    auto laid(const Surface_state& held, const Strand_guide& path, const Dual<2> level, const bool hanging, const Open open) const -> Surface_state;
#endif
} material_embedded_fibers;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Open>
[[gnu::always_inline]] inline auto material_embedded_fibers::laid(const Surface_state& held, const Strand_guide& path, const Dual<2> level, const bool hanging, const Open open) const
    -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto covered = [&]() __attribute__((always_inline)) {
            const Strand_sample fiber = strands.sampled(path);
            const auto shown = [&]() __attribute__((always_inline)) {
                const bool resolved = fiber.element != 0U;
                const float4 draw = resolved ? unit_draws(fiber.element, strands.seed) : float4(0.5F);
                const Dual<2> exposed = open(fiber, draw);
                const float lost = resolved ? float(draw.y < shed) : shed;
                const Dual<2> share = saturate(fiber.area()) * exposed * (1.0F - lost);
                const float turned = aging + metal::min(aging, 1.0F - aging) * (2.0F * draw.z - 1.0F);
                const float tone = resolved && variety > 0.0F ? lognormal(variety, normal_quantile(draw.w)) : 1.0F;
                const auto surface = dielectric_surface(metal::saturate(metal::mix(float3(color), float3(aged), turned) * tone), roughness);
                return held.replaced(surface, share, held.constituent + 1U).raised(fiber.height * (exposed * (1.0F - (hanging ? lost : 2.0F * lost))) + level * share);
            };
            return fiber.coverage() > 0.0F ? shown() : held;
        };
        return strands.active() ? covered() : held;
    });
}

[[gnu::always_inline]] inline auto material_embedded_fibers::bared(const Surface_state& held, const Strand_guide path, const Dual<2> depth) const -> Surface_state {
    return laid(held, path, Dual<2>(), false, [&](const Strand_sample& fiber, const float4 draw) __attribute__((always_inline)) {
        constexpr float sharpness = 8.0F;
        const Dual<2> hidden = cover > 0.0F ? cover * exp(max(depth, 0.0F) * safe_div(-1.0F, strands.width)) : Dual<2>();
        return fiber.element != 0U ? saturate(0.5F + sharpness * (draw.x - hidden)) : 1.0F - hidden;
    });
}

[[gnu::always_inline]] inline auto material_embedded_fibers::spanning(const Surface_state& held, const Strand_guide path, const Dual<2> inside, const Dual<2> level) const -> Surface_state {
    const auto open = [&](const Strand_sample& fiber, const float4) __attribute__((always_inline)) {
        const auto anchored = [&] { return shape_coverage(fiber.run * metal::dot(metric_relief(held.site, inside).slope, safe_normalize(metric_relief(held.site, fiber.run).slope)) - inside); };
        return fiber.element != 0U ? anchored() : 0.5F * saturate(1.0F + inside * (2.0F / strands.length));
    };
    return inside.value < 0.0F && inside.value > -0.5F * strands.length ? laid(held, path, level, true, open) : held;
}

[[gnu::always_inline]] inline auto material_embedded_fibers::operator()(const Surface_state held) const -> Surface_state {
    return bared(held, straight_guide(held.stock, 0.0F, held.period), held.surroundings.worn);
}

#endif
