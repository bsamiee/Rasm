#pragma once

#include "../../shading/primitives.h"
#include "../../shading/parameter.h"

#ifdef __METAL_VERSION__
#include "../../shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_weave_figure_side = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_weave_figure {
    uint32_t rows PARAMETER(parameter_unit_one, 0U, 4294967295U, "Quarter of the drawing, one bit per place, mirrored across both axes")[material_weave_figure_side];
    simd_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the whole mirrored drawing, 0 for none") USUAL(0.02F, 0.6F);
#ifdef __METAL_VERSION__
    auto drawn() const -> bool { return metal::all(extent > 0.0F); }

    auto cell() const -> float { return 0.5F * metal::min(extent.x, extent.y) / float(material_weave_figure_side); }

    auto inked() const -> float {
        const uint places = fold(Steps<material_weave_figure_side>(), 0U, [&](const uint row, const uint sum) { return sum + metal::popcount(rows[row]); });
        return float(places) / float(material_weave_figure_side * material_weave_figure_side);
    }

    auto share(const float2 at) const -> float {
        const float2 place = (1.0F - metal::abs(2.0F * metal::fract(at / extent) - 1.0F)) * float(material_weave_figure_side);
        const float2 local = metal::fract(place) - 0.5F;
        const metal::float3x2 weights(0.5F * (0.5F - local) * (0.5F - local), 0.75F - local * local, 0.5F * (0.5F + local) * (0.5F + local));
        const auto beside = [](const float at_place) { return uint3(metal::clamp(int(at_place) + int3(-1, 0, 1), 0, material_weave_figure_side - 1)); };
        const metal::float2x3 across = metal::transpose(weights);
        const uint3 lines = beside(place.y);
        return fold(Steps<3U>(), 0.0F, [&](const uint line, const float sum) { return sum + across[1][line] * metal::dot(across[0], float3((uint3(rows[lines[line]]) >> beside(place.x)) & 1U)); });
    }

    auto inside(const float2 at, const float width) const -> float {
        const float sharp = metal::smoothstep(-0.5F, 0.5F, (share(at) - 0.5F) / metal::max(width / cell(), 1.0F));
        return metal::mix(sharp, inked(), metal::smoothstep(0.25F, 1.0F, width / (2.0F * cell() * float(material_weave_figure_side))));
    }
#endif
} material_weave_figure;
