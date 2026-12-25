#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/flow.h"
#include "graphics/shading/sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { optical_flow_most_steps = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Optical_flow {
    float contrast MEANING("Lightness step per pixel below which a patch takes the motion around it");
    float outlier MEANING("Lightness error at which a texel loses half its say, as where a surface comes into view");
    uint32_t steps PARAMETER("1", 1, optical_flow_most_steps, "Refinements of each vector") USUAL(3, 6);
} Optical_flow;

typedef struct Flow_agreement {
    float tolerance MEANING("Pixels two directions may disagree by and still be trusted");
    float relative MEANING("Share of its length a vector may disagree by on top");
} Flow_agreement;

typedef struct Interpolated_frame {
    float moment MEANING("Share of the way from the first picture to the second");
    float reach MEANING("Longest motion in pixels between the pictures");
    uint32_t tile MEANING("Side in pixels of the tiles that hold the fastest motion");
} Interpolated_frame;

static_assert(sizeof(Optical_flow) == 12U && alignof(Optical_flow) == 4U);
static_assert(sizeof(Flow_agreement) == 8U && alignof(Flow_agreement) == 4U);
static_assert(sizeof(Interpolated_frame) == 12U && alignof(Interpolated_frame) == 4U);

#ifdef __METAL_VERSION__
namespace flow_matching {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant int patch_radius = 2;
constexpr constant int candidate_step = 2;
constexpr constant int patch_side = 2 * patch_radius + 1;
constexpr constant int window_side = patch_side + 2;

// --- [TYPES] ---------------------------------------------------------------------------

struct Flat_depth {
    metal_depth_range range;

    static auto metric() -> bool { return false; }

    static auto covers(const float) -> bool { return true; }

    auto operator()(const float2) const -> float { return 0.0F; }
};

struct Matcher {
    metal::texture2d<float> target;
    metal::array<float3, uint(window_side * window_side)> window;
    float2 at;
    Optical_flow settings;

    auto lightness(const int2 place) const -> float3 { return window[uint((place.y + patch_radius + 1) * window_side + place.x + patch_radius + 1)]; }

    auto slope(const int2 place) const -> metal::float2x3 {
        const int2 x(1, 0);
        return 0.5F * metal::float2x3(lightness(place + x) - lightness(place - x), lightness(place + x.yx) - lightness(place - x.yx));
    }

    auto error(const int2 place, const float2 motion) const -> float3 {
        return metal::sqrt(metal::max(target.sample(shading::flow_linear, at + float2(place) + motion).rgb, 0.0F)) - lightness(place);
    }

    auto trust(const float3 difference) const -> float { return 1.0F / (1.0F + metal::length_squared(difference) / (settings.outlier * settings.outlier)); }

    template <int Stride, typename State, typename Step>
    static auto over(const State start, const Step step) -> State {
        return fold(Steps<uint((patch_side * patch_side + Stride - 1) / Stride)>(), start, [&](const uint tap, const State held) {
            const int texel = int(tap) * Stride;
            return step(int2(texel % patch_side, texel / patch_side) - patch_radius, held);
        });
    }

    auto cost(const float2 motion) const -> float {
        return over<2>(0.0F, [&](const int2 place, const float held) {
            const float3 difference = error(place, motion);
            return held + metal::length_squared(difference) * trust(difference);
        });
    }

    auto refined(const float2 start, const float2 prior) const -> float3 {
        const auto measured = [&](const float2 motion) {
            return over<1>(metal::float2x3(0.0F), [&](const int2 place, const metal::float2x3 held) {
                const float3 difference = error(place, motion);
                const metal::float2x3 change = slope(place);
                const float3 information(metal::length_squared(change[0]), metal::dot(change[0], change[1]), metal::length_squared(change[1]));
                return held + metal::float2x3(information, float3(difference * change, 1.0F)) * trust(difference);
            });
        };
        constexpr float texels(patch_side * patch_side);
        const float stiffness = settings.contrast * settings.contrast * texels;
        const float2 motion = fold(Steps<optical_flow_most_steps>(settings.steps), start, [&](const uint, const float2 held) {
            const metal::float2x3 normal = measured(held);
            const float2 diagonal = normal[0].xz + stiffness;
            const float2 wanted = stiffness * (prior - held) - normal[1].xy;
            const float2 step = (diagonal.yx * wanted - normal[0].y * wanted.yx) / metal::max(diagonal.x * diagonal.y - normal[0].y * normal[0].y, FLT_MIN);
            return held + step * metal::min(1.0F, float(patch_radius) / metal::max(metal::length(step), FLT_MIN));
        });
        const metal::float2x3 normal = measured(motion);
        const float2 spread = 0.5F * float2(normal[0].x + normal[0].z, normal[0].x - normal[0].z);
        const float least = metal::max(spread.x - metal::length(float2(spread.y, normal[0].y)), 0.0F);
        return float3(motion, normal[1].z / texels * least / metal::max(least + stiffness, FLT_MIN));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint... Tap>
static inline auto window_of(const metal::texture2d<float> image, const int2 id, metal::integer_sequence<uint, Tap...>) -> metal::array<float3, sizeof...(Tap)> {
    return {{metal::sqrt(metal::max(image.read(shading::flow_nearest, id, int2(int(Tap) % window_side, int(Tap) / window_side) - patch_radius - 1).rgb, 0.0F))...}};
}

static inline auto matched(const metal::texture2d<float> reference, const metal::texture2d<float> target, const metal::texture2d<float> coarse, const Optical_flow settings, const uint2 id) -> float4 {
    const auto window = window_of(reference, int2(id), metal::make_integer_sequence<uint, uint(window_side * window_side)>{});
    const Matcher matcher{target, window, shading::sample_position(id), settings};
    const float guide = metal::dot(matcher.lightness(int2(0)), 1.0F / 3.0F);
    const float2 scale = float2(texture_extent(reference)) / float2(texture_extent(coarse));
    const float2 above = matcher.at / scale;
    const auto stored = [&](const int2 step) {
        const int2 texel = int2(above) + step;
        const float4 held = coarse.read(shading::flow_nearest, texel);
        const float likeness = (held.w - guide) / settings.outlier;
        return float3(held.xy * scale, metal::exp(-metal::length_squared(float2(texel) + 0.5F - above)) * (held.z + FLT_EPSILON) / (1.0F + likeness * likeness));
    };
    const float3 mean = fold(Steps<9U>(), float3(0.0F), [&](const uint tap, const float3 held) {
        const float3 near = stored(int2(int(tap % 3U), int(tap / 3U)) - 1);
        return held + float3(near.xy, 1.0F) * near.z;
    });
    const float2 prior = mean.xy / metal::max(mean.z, FLT_MIN);
    const float3 best = fold(Steps<5U>(), float3(prior, matcher.cost(prior)), [&](const uint index, const float3 held) {
        const int2 heading(int(index == 1U) - int(index == 2U), int(index == 3U) - int(index == 4U));
        const float2 candidate = stored(heading * candidate_step).xy;
        const float cost = matcher.cost(candidate);
        return cost < held.z ? float3(candidate, cost) : held;
    });
    return float4(matcher.refined(best.xy, prior), guide);
}

static inline auto agreed(const metal::texture2d<float> forward, const metal::texture2d<float> backward, const Flow_agreement settings, const uint2 id) -> float4 {
    const float2 motion = forward.read(id).xy;
    const float2 landed = shading::sample_position(id) + motion;
    const float2 returned = backward.sample(shading::flow_linear, landed).xy;
    const float limit = metal::max(settings.tolerance + settings.relative * (metal::length(motion) + metal::length(returned)), FLT_MIN);
    const bool inside = shading::inside_extent(landed, texture_extent(forward));
    return float4(motion, inside ? 1.0F - metal::smoothstep(limit, 2.0F * limit, metal::length(motion + returned)) : 0.0F, 0.0F);
}

}
#endif
