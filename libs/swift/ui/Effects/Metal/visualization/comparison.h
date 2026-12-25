#pragma once

#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Comparison {
    shader_image_comparison held;

    auto aligned(const float2 at) const -> float2 { return transform(held.alignment) * float3(at, 1.0F); }

    auto behind(const float2 at, const float2 pixel) const -> float { return field_coverage(held.divider - at[held.vertical & 1U], pixel[held.vertical & 1U]); }

    template <typename First, typename Second>
    auto level(const First first, const Second second) const -> float {
        struct Match {
            float2 squared;
            float2 lightness;
        };

        constexpr uint widest = 2U * shader_comparison_most_reach + 1U;
        const int reach = int(metal::min(held.reach, uint(shader_comparison_most_reach)));
        const int side = 2 * reach + 1;
        const float4 own_first = first(float2(0.0F));
        const float4 own_second = second(float2(0.0F));
        const float4 residual = own_first - own_second;
        const Match best = fold(
            Steps<widest * widest>(uint(side * side)),
            Match{float2(metal::length_squared(residual)), float2(residual.x)},
            [&](const uint index, const Match closest) {
                const float2 shift = float2(int2(int(index) % side, int(index) / side) - reach);
                const auto nearest = [&] {
                    const float4 forward = own_first - second(shift);
                    const float4 backward = first(shift) - own_second;
                    const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
                    const bool2 nearer = squared < closest.squared;
                    return Match{metal::select(closest.squared, squared, nearer), metal::select(closest.lightness, float2(forward.x, backward.x), nearer)};
                };
                return metal::any(shift != 0.0F) && metal::length_squared(shift) <= float(reach * reach) ? nearest() : closest;
            },
            [&](const Match closest) { return metal::any(closest.squared > held.tolerance * held.tolerance); });
        const float2 weight = metal::select(float2(0.5F), float2(best.squared.x > best.squared.y, best.squared.y > best.squared.x), best.squared.x != best.squared.y);
        const float lightness = metal::dot(weight, best.lightness);
        const float energy = metal::saturate((metal::sqrt(metal::max(best.squared.x, best.squared.y)) - held.tolerance) * held.gain);
        return held.mode == shader_comparison_mode_signed_lightness ? 0.5F + metal::copysign(0.5F * energy, lightness != 0.0F ? lightness : residual.x) : energy;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto oklab_premultiplied(const float4 pixel, const metal_display_encoding encoding) -> float4 {
    return float4(rgb_to_oklab(display_decoded(unpremultiply(pixel).rgb, encoding)) * pixel.a, pixel.a);
}
