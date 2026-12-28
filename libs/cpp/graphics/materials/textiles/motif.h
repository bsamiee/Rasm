#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_weave_figure_side = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_weave_figure {
    uint32_t rows PARAMETER(parameter_unit_one, 0U, 4294967295U, "Quarter of the drawing, one bit per place, mirrored across both axes, or the whole of a straight one")[material_weave_figure_side];
    simd_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the whole drawing, 0 for none") USUAL(0.02F, 0.6F);
    uint32_t straight PARAMETER(parameter_unit_one, 0, 1, "1 where the drawing repeats without mirroring");
#ifdef __METAL_VERSION__
    auto drawn() const -> bool { return metal::all(extent > 0.0F); }

    auto cell() const -> float { return (straight != 0U ? 1.0F : 0.5F) * metal::min(extent.x, extent.y) / float(material_weave_figure_side); }

    auto inked() const -> float {
        const uint places = fold(Steps<material_weave_figure_side>(), 0U, [&](const uint row, const uint sum) { return sum + metal::popcount(rows[row]); });
        return float(places) / float(material_weave_figure_side * material_weave_figure_side);
    }

    auto share(const float2 at) const -> Dual<2> {
        const float2 turn = metal::fract(at / extent);
        const float2 place = (straight != 0U ? turn : 1.0F - metal::abs(2.0F * turn - 1.0F)) * float(material_weave_figure_side);
        const float2 local = metal::fract(place) - 0.5F;
        const metal::float3x2 weights(0.5F * (0.5F - local) * (0.5F - local), 0.75F - local * local, 0.5F * (0.5F + local) * (0.5F + local));
        const auto beside = [&](const float at_place) {
            const int3 near = int(at_place) + int3(-1, 0, 1);
            return uint3(straight != 0U ? near & (material_weave_figure_side - 1) : metal::clamp(near, 0, material_weave_figure_side - 1));
        };
        const metal::float2x3 across = metal::transpose(weights);
        const auto rates = metal::transpose(metal::float3x2(local - 0.5F, -2.0F * local, local + 0.5F));
        const uint3 columns = beside(place.x);
        const uint3 lines = beside(place.y);
        constexpr float3 bends(1.0F, -2.0F, 1.0F);
        const Dual<2> field = fold(Steps<3U>(), Dual<2>(), [&](const uint line, const Dual<2> sum) {
            const float3 ink = float3((uint3(rows[lines[line]]) >> columns) & 1U);
            const float filled = metal::dot(across[0], ink);
            const float slope = metal::dot(rates[0], ink);
            const float mixed = rates[1][line] * slope;
            const metal::float2x2 curvature(across[1][line] * metal::dot(bends, ink), mixed, mixed, bends[line] * filled);
            return sum + Dual<2>(across[1][line] * filled, float2(across[1][line] * slope, rates[1][line] * filled), curvature);
        });
        const float2 scale = straight != 0U ? float2(1.0F) : -2.0F * metal::sign(2.0F * turn - 1.0F);
        return field.pulled_back(Dual<2>::diagonal(scale * float(material_weave_figure_side) / extent));
    }

    auto inside(const Dual<2> ink, const float width) const -> Dual<2> {
        const float blended = metal::smoothstep(0.25F, 1.0F, width / metal::min(extent.x, extent.y));
        const float span = metal::max(width / cell(), 1.0F);
        const Dual<2> resolved = smoothstep(-0.5F, 0.5F, (ink - 0.5F) / span);
        return blended > 0.0F ? mix(resolved, inked(), blended) : resolved;
    }

    auto inside(const float2 at, const float width) const -> Dual<2> { return width >= metal::min(extent.x, extent.y) ? Dual<2>(inked()) : inside(share(at), width); }
#endif
} material_weave_figure;
