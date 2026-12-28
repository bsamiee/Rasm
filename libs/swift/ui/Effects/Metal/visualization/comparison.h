#pragma once

#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/color/perceptual.h"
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
        const float tolerance = held.tolerance * held.tolerance;
        const float4 own_first = first(float2(0.0F));
        const float4 own_second = second(float2(0.0F));
        const float4 residual = own_first - own_second;
        const auto unresolved = [&](const Match closest) { return metal::any(closest.squared > tolerance); };
        const Match best = fold(
            Steps<widest>(uint(2 * reach + 1)),
            Match{float2(metal::length_squared(residual)), float2(residual.x)},
            [&](const uint row, const Match above) {
                const int y = int(row) - reach;
                const int radius = int(metal::sqrt(float(reach * reach - y * y)));
                return fold(
                    Steps<widest>(uint(2 * radius + 1)),
                    above,
                    [&](const uint column, const Match closest) {
                        const int x = int(column) - radius;
                        const float2 shift{float(x), float(y)};
                        const bool neighbor = x != 0 || y != 0;
                        const auto nearer = [&](const uint side, const auto delta) {
                            const auto measured = [&] {
                                const float4 difference = delta();
                                const float squared = metal::length_squared(difference);
                                return squared < closest.squared[side] ? float2(squared, difference.x) : float2(closest.squared[side], closest.lightness[side]);
                            };
                            return neighbor && closest.squared[side] > tolerance ? measured() : float2(closest.squared[side], closest.lightness[side]);
                        };
                        const float2 forward = nearer(0U, [&] { return own_first - second(shift); });
                        const float2 backward = nearer(1U, [&] { return first(shift) - own_second; });
                        return Match{float2(forward.x, backward.x), float2(forward.y, backward.y)};
                    },
                    unresolved);
            },
            unresolved);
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
