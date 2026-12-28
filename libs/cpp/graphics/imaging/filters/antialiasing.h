#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { edge_search_limit = 255U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Antialias {
    Light_weights light MEANING("Shares of the channels in the light whose steps are edges");
    float threshold MEANING("Contrast of display codes above which a step is an edge");
    uint32_t search MEANING("Pixels walked along an edge to find its ends");
    uint32_t encoded MEANING("1 for a picture in display codes, 0 for linear light");
} Antialias;

static_assert(sizeof(Antialias) == 24U && alignof(Antialias) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto edge_signal(const float4 color, const Antialias record) -> float2 {
    const float coverage = association(color.a);
    const float3 straight = color.rgb / coverage;
    return float2(record.light(record.encoded != 0U ? straight : srgb_encoded(straight)) * coverage, color.a);
}

struct Light_mix {
    bool encoded;

    auto operator()(const float4 color, const float4 other, const float share) const -> float4 {
        const auto decoded = [](const float4 stored) { return map_unpremultiplied(stored, [](const float3 rgb) { return srgb_decoded(rgb); }); };
        const auto held = [&] { return map_unpremultiplied(metal::mix(decoded(color), decoded(other), share), [](const float3 rgb) { return srgb_encoded(rgb); }); };
        return encoded && share > 0.0F ? held() : metal::mix(color, other, share);
    }
};

template <typename Signal, typename Color, typename Protection>
static inline auto antialiased(const Signal signal, const Color color, const Protection protection, const float2 point, const float pixel, const Antialias record) -> float4 {
    const float2 x(pixel, 0.0F);
    const float2 y = x.yx;
    const float2 middle = signal(point);
    const metal::float2x4 around = metal::transpose(metal::float4x2(signal(point - x), signal(point + x), signal(point - y), signal(point + y)));
    const metal::float2x4 change(metal::abs(around[0] - middle.x), metal::abs(around[1] - middle.y));
    const auto peak = [](const float4 value) { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); };
    const bool opaque = peak(change[1]) <= peak(change[0]);
    const float4 contrast = opaque ? change[0] : change[1];
    const float4 levels = opaque ? around[0] : around[1];
    const float mid = opaque ? middle.x : middle.y;
    const bool2 first = contrast.xz > contrast.yw;
    const float2 sides = metal::max(contrast.xz, contrast.yw);
    const float2 beyond = metal::select(levels.yw, levels.xz, first);
    const float2 beside = first.x ? -x : x;
    const float2 above = first.y ? -y : y;
    const bool upright = sides.x > sides.y;
    const float2 across = upright ? beside : above;
    const float strongest = metal::max(sides.x, sides.y);
    const float exposed = strongest > metal::max(record.threshold, 0.0F) ? 1.0F - metal::saturate(protection(point)) : 0.0F;
    const auto blended = [&] {
        const float span = 1.0F / ((upright ? beyond.x : beyond.y) - mid);
        const auto crossed = [&](const float2 at) { return (signal(at)[opaque ? 0 : 1] - mid) * span; };
        const Steps<edge_search_limit> search(metal::max(record.search, 1U));
        struct Edge_end {
            float distance;
            float shift;
        };
        const auto traced = [&](const float2 step, const auto shifted) {
            return fold(
                search,
                Edge_end{0.0F, 0.0F},
                [&](const uint index, const Edge_end held) {
                    const float shift = shifted(point + float(index + 1U) * step);
                    return Edge_end{held.distance + float(shift == 0.0F), shift};
                },
                [](const Edge_end end) { return end.shift == 0.0F; });
        };
        const auto straight = [&] {
            const auto followed = [&](const float2 along) {
                return traced(along, [&](const float2 at) {
                    const float2 pair(crossed(at), crossed(at + across));
                    const auto stepped = [&] { return crossed(at - across) > 0.5F && crossed(at - across - along) < 0.5F ? 0.0F : metal::saturate(pair.x + pair.y - 1.0F); };
                    return pair.y - pair.x < 0.5F ? 1.0F + stepped() : 0.0F;
                });
            };
            const Edge_end before = followed(-across.yx);
            const Edge_end after = followed(across.yx);
            const Edge_end nearest = before.distance < after.distance ? before : after;
            return metal::max(nearest.shift - 1.0F, 0.0F) * metal::saturate(0.5F - (nearest.distance + 0.5F) / (before.distance + after.distance + 1.0F));
        };
        const auto climbed = [&](const float2 forward, const float2 outward) {
            return traced(forward, [&](const float2 at) { return crossed(at) > 0.5F ? 0.5F : crossed(at + outward) < 0.5F ? -0.5F : 0.0F; });
        };
        const auto diagonal = [&] {
            const Edge_end before = climbed(beside - above, beside);
            const Edge_end after = climbed(above - beside, above);
            const float place = (before.distance + 0.5F) / (before.distance + after.distance + 1.0F);
            const float leg = metal::saturate(0.5F + metal::abs(1.0F - 2.0F * place) * (place < 0.5F ? before.shift : after.shift));
            return float2(0.5F * leg * leg, before.distance + after.distance);
        };
        const bool cornered = metal::min(sides.x, sides.y) > 0.5F * strongest && crossed(point + beside + above) > 0.5F && crossed(point - beside - above) < 0.5F;
        const float2 slanted = cornered ? diagonal() : float2(0.0F);
        const bool sloped = slanted.y >= 2.0F;
        const float share = sloped ? slanted.x : straight();
        const float mask = share > 0.0F ? metal::min(exposed, 1.0F - metal::saturate(protection(point + across))) : 0.0F;
        return Light_mix{record.encoded != 0U}(color(point), sloped ? 0.5F * (color(point + beside) + color(point + above)) : color(point + across), share * mask);
    };
    return exposed > 0.0F ? blended() : color(point);
}
#endif
