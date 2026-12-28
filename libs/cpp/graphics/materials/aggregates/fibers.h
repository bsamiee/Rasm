#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_embedded_fibers {
    material_strands strands MEANING("Straw, chaff, hair or bast in a mix, their density the mean number lying at its face");
    packed_float3 color COLOR("Color of a fresh fiber, linear Rec.709");
    packed_float3 aged COLOR("Color sun, rain or fire turned it, linear Rec.709");
    float aging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of that change");
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between fibers") USUAL(0.05F, 0.4F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a fiber") USUAL(0.4F, 0.8F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fibers at a fresh face that its paste hides") USUAL(0.3F, 0.9F);
    float shed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bared fibers that rotted or fell out and left their print") USUAL(0.0F, 0.6F);
    float tie PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How much longer they hold a flake that has cracked, as the logarithm of time") USUAL(0.0F, 1.5F);
#ifdef __METAL_VERSION__
    auto bared(const Surface_state held, const struct Strand_guide path, const Dual<2> depth) const -> Surface_state;
#endif
    STAGE
} material_embedded_fibers;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_embedded_fibers::bared(const Surface_state held, const Strand_guide path, const Dual<2> depth) const -> Surface_state {
    constexpr float sharpness = 8.0F;
    const auto lying = [&] {
        const Strand_sample fiber = strands.drawn<material_strand_tooled>(path);
        const auto shown = [&] {
            const float4 draw = unit_draws(pcg(uint4(fiber.element, strands.seed, 0U, 0U)));
            const bool resolved = fiber.element != 0U;
            const Dual<2> hidden = cover * exp(max(depth, 0.0F) * safe_div(-1.0F, strands.width));
            const Dual<2> open = resolved ? saturate(0.5F + sharpness * (draw.x - hidden)) : 1.0F - hidden;
            const float lost = resolved ? float(draw.y < shed) : shed;
            const Dual<2> share = saturate(fiber.area()) * open;
            const float turned = metal::saturate(2.0F * aging * (resolved ? draw.z : 0.5F));
            const float tone = resolved ? lognormal(variety, normal_quantile(draw.w)) : 1.0F;
            const auto surface = roughened(dielectric_surface(metal::saturate(metal::mix(float3(color), float3(aged), turned) * tone), roughness), fiber.spread, held.site);
            const Dual<2> rise = fiber.height * (open * (1.0F - 2.0F * lost));
            return held.replaced(surface, share * (1.0F - lost), held.constituent + 1U).raised(rise);
        };
        return fiber.coverage() > 0.0F ? shown() : held;
    };
    return strands.active() ? lying() : held;
}

inline auto material_embedded_fibers::operator()(const Surface_state held) const -> Surface_state { return bared(held, straight_guide(held.site, 0.0F), held.surroundings.worn); }

#endif
