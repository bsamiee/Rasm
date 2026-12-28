#pragma once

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

    auto shown(const Surface_state held, const Strand_sample fiber, const Dual<2> open, const Dual<2> level = 0.0F) const -> Surface_state;
    auto bared(const Surface_state held, const Strand_guide path, const Dual<2> depth) const -> Surface_state;
    auto spanning(const Surface_state held, const Strand_guide path, const Dual<2> inside, const Dual<2> level) const -> Surface_state;
#endif
    STAGE
} material_embedded_fibers;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_embedded_fibers::shown(const Surface_state held, const Strand_sample fiber, const Dual<2> open, const Dual<2> level) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const bool resolved = fiber.element != 0U;
        const float4 draw = resolved ? unit_draws(fiber.element, strands.seed) : float4(0.5F);
        const float lost = resolved ? float(draw.y < shed) : shed;
        const Dual<2> share = saturate(fiber.area()) * open * (1.0F - lost);
        const float turned = metal::saturate(2.0F * aging * draw.z);
        const float tone = resolved ? lognormal(variety, normal_quantile(draw.w)) : 1.0F;
        const auto surface = dielectric_surface(metal::saturate(metal::mix(float3(color), float3(aged), turned) * tone), roughness);
        return held.replaced(surface, share, held.constituent + 1U).raised(fiber.height * (open * (1.0F - 2.0F * lost)) + level * share);
    });
}

[[gnu::always_inline]] inline auto material_embedded_fibers::bared(const Surface_state held, const Strand_guide path, const Dual<2> depth) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float sharpness = 8.0F;
        const auto lying = [&]() __attribute__((always_inline)) {
            const Strand_sample fiber = strands.sampled(path);
            const auto opened = [&]() __attribute__((always_inline)) {
                const Dual<2> hidden = cover * exp(max(depth, 0.0F) * safe_div(-1.0F, strands.width));
                const Dual<2> open = fiber.element != 0U ? saturate(0.5F + sharpness * (unit_draws(fiber.element, strands.seed).x - hidden)) : 1.0F - hidden;
                return shown(held, fiber, open);
            };
            return fiber.coverage() > 0.0F ? opened() : held;
        };
        return strands.active() ? lying() : held;
    });
}

[[gnu::always_inline]] inline auto material_embedded_fibers::spanning(const Surface_state held, const Strand_guide path, const Dual<2> inside, const Dual<2> level) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto hanging = [&]() __attribute__((always_inline)) {
            const Strand_sample fiber = strands.sampled(path);
            const auto held_fast = [&]() __attribute__((always_inline)) {
                const float2 ahead = metric_relief(held.site, fiber.run).slope;
                const float climb = metal::dot(metric_relief(held.site, inside).slope, safe_normalize(ahead));
                const Dual<2> middle = inside - fiber.run * climb;
                const Dual<2> anchored = fiber.element != 0U ? shape_coverage(-middle) : 0.5F * saturate(1.0F + inside * (2.0F / strands.length));
                const float gone = fiber.element != 0U ? float(unit_draws(fiber.element, strands.seed).y < shed) : 0.0F;
                return shown(held, fiber, anchored * (1.0F - gone), level);
            };
            return fiber.coverage() > 0.0F ? held_fast() : held;
        };
        return strands.active() && inside.value < 0.0F && inside.value > -0.5F * strands.length ? hanging() : held;
    });
}

[[gnu::always_inline]] inline auto material_embedded_fibers::operator()(const Surface_state held) const -> Surface_state {
    return bared(held, straight_guide(held.stock, 0.0F, held.period), held.surroundings.worn);
}

#endif
