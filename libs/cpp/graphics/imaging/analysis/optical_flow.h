#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_flow_most_steps = 32, imaging_flow_most_tile = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Imaging_flow_role : uint32_t {
    imaging_flow_role_first MEANING("The earlier picture, in linear light"),
    imaging_flow_role_second MEANING("The later picture"),
    imaging_flow_role_forward MEANING("Pixels from each point of the first picture to its place in the second, with confidence in the third lane, below 0 all over past a cut"),
    imaging_flow_role_backward MEANING("The same from the second picture to the first"),
    imaging_flow_role_picture MEANING("The frame between them")
} Imaging_flow_role;

typedef struct Imaging_flow {
    float contrast PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Lightness step a pixel below which a patch takes the motion around it") USUAL(0.002F, 0.05F);
    float outlier PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Lightness error at which a texel loses half its say, as where a surface comes into view") USUAL(0.05F, 0.2F);
    float reach PARAMETER(parameter_unit_one, 0.0F, 16384.0F, "Pixels a point may move between the pictures") USUAL(16.0F, 512.0F);
    float tolerance PARAMETER(parameter_unit_one, 0.0001F, 1024.0F, "Pixels the two directions may disagree by and still be trusted") USUAL(0.25F, 2.0F);
    float relative PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length a vector may disagree by on top") USUAL(0.0F, 0.2F);
    float cut PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the textured picture that has to agree for both to be one shot, 0 to find no cut") USUAL(0.1F, 0.5F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, imaging_flow_most_steps, "Refinements of each vector") USUAL(3, 6);
} Imaging_flow;

typedef struct Imaging_frame_between {
    float moment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the first picture to the second");
    uint32_t tile PARAMETER(parameter_unit_one, 1, imaging_flow_most_tile, "Side in pixels of the tiles that hold the fastest motion") USUAL(8, 64);
} Imaging_frame_between;

static_assert(sizeof(Imaging_flow) == 28U && alignof(Imaging_flow) == 4U);
static_assert(sizeof(Imaging_frame_between) == 8U && alignof(Imaging_frame_between) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Imaging_flow imaging_flow_footage = {.contrast = 0.004F, .outlier = 0.12F, .reach = 128.0F, .tolerance = 0.5F, .relative = 0.02F, .cut = 0.25F, .steps = 3U};

#ifndef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Imaging_frame_pair {
    Imaging_flow flow;
    const Imaging_frame_between* _Nullable between MEANING("Frame to make between the two pictures, null for their motion alone");
} Imaging_frame_pair;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that find the motion between two pictures, and the frame between them where one is asked for") size_t
    imaging_flow_plan(const Imaging_frame_pair* _Nonnull pair, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else
namespace flow_matching {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant int patch_radius = 2;
constexpr constant int candidate_step = 2;
constexpr constant int patch_side = 2 * patch_radius + 1;
constexpr constant int patch_texels = patch_side * patch_side;
constexpr constant int window_side = patch_side + 2;
constexpr constant float settled_step = 1.0F / 64.0F;
constexpr constant float rival_distance = 1.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Flat_depth {
    auto operator()(const float2) const -> float { return 0.0F; }
};

struct Patch {
    metal::array<half3, uint(window_side* window_side)> window;

    static auto spot(const int tap) -> int2 { return int2(tap % patch_side, tap / patch_side) - patch_radius; }

    static auto tap(const int2 spot) -> uint { return uint((spot.y + patch_radius) * patch_side + spot.x + patch_radius); }

    template <int Stride = 1, typename Value>
    static auto mean(const Value value) {
        return [&]<uint... Tap>(metal::integer_sequence<uint, Tap...>) __attribute__((always_inline)) { return (... + value(spot(int(Tap) * Stride))) * (1.0F / float(sizeof...(Tap))); }(
                   metal::make_integer_sequence<uint, uint((patch_texels + Stride - 1) / Stride)>{});
    }

    auto lightness(const int2 spot) const -> float3 { return float3(window[uint((spot.y + patch_radius + 1) * window_side + spot.x + patch_radius + 1)]); }

    auto slope(const int2 spot) const -> metal::float2x3 {
        const int2 x(1, 0);
        return 0.5F * metal::float2x3(lightness(spot + x) - lightness(spot - x), lightness(spot + x.yx) - lightness(spot - x.yx));
    }
};

struct Drift {
    float3 offset;
    float gain;
};

struct Relighting {
    Patch patch;
    float3 mean;
    float share;
    float contrast;

    [[gnu::always_inline]] static auto over(const thread Patch& patch, const float noise) -> Relighting {
        const float3 mean = Patch::mean([&](const int2 spot) { return patch.lightness(spot); });
        const float contrast = Patch::mean([&](const int2 spot) { return metal::length_squared(patch.lightness(spot) - mean); });
        const float steepness = Patch::mean([&](const int2 spot) { return squared(patch.slope(spot)); });
        return {patch, mean, steepness / (steepness + noise), contrast + noise};
    }

    static auto squared(const metal::float2x3 change) -> float { return metal::length_squared(change[0]) + metal::length_squared(change[1]); }

    template <int Stride = 1, typename Change>
    [[gnu::always_inline]] auto drift(const Change change) const -> Drift {
        const float3 offset = share * Patch::mean<Stride>(change);
        return {offset, share * Patch::mean<Stride>([&](const int2 spot) { return metal::dot(patch.lightness(spot) - mean, change(spot) - offset); }) / contrast};
    }

    auto light(const Drift drift, const int2 spot) const -> float3 { return drift.offset + drift.gain * (patch.lightness(spot) - mean); }
};

struct Matcher {
    metal::texture2d<float> target;
    Patch patch;
    Relighting relighting;
    float2 at;
    Drift across;
    Drift down;
    float doubt;
    float noise;

    [[gnu::always_inline]] static auto over(const metal::texture2d<float> target, const thread Patch& patch, const float2 at, const Imaging_flow settings) -> Matcher {
        const float noise = settings.contrast * settings.contrast;
        const Relighting relighting = Relighting::over(patch, noise);
        const Drift across = relighting.drift([&](const int2 spot) { return patch.slope(spot)[0]; });
        const Drift down = relighting.drift([&](const int2 spot) { return patch.slope(spot)[1]; });
        const Matcher matcher{target, patch, relighting, at, across, down, 1.0F / (settings.outlier * settings.outlier), noise};
        const float whole = Patch::mean([&](const int2 spot) { return Relighting::squared(patch.slope(spot)); });
        const float left = Patch::mean([&](const int2 spot) { return Relighting::squared(matcher.slope(spot)); });
        return {target, patch, relighting, at, across, down, matcher.doubt, noise * safe_div(left, whole, 1.0F)};
    }

    auto slope(const int2 spot) const -> metal::float2x3 { return patch.slope(spot) - metal::float2x3(relighting.light(across, spot), relighting.light(down, spot)); }

    template <int Stride>
    [[gnu::always_inline]] auto errors(const float2 motion) const {
        const auto difference = [&](const int2 spot) { return metal::sqrt(metal::max(target.sample(shading::flow_linear, at + float2(spot) + motion).rgb, 0.0F)) - patch.lightness(spot); };
        const auto raw = collected<uint(patch_texels)>([&](const uint tap) __attribute__((always_inline)) { return int(tap) % Stride == 0 ? difference(Patch::spot(int(tap))) : float3(0.0F); });
        const Drift drift = relighting.drift<Stride>([&](const int2 spot) { return raw[Patch::tap(spot)]; });
        return [=, held = relighting](const int2 spot) __attribute__((always_inline)) { return raw[Patch::tap(spot)] - held.light(drift, spot); };
    }

    auto trust(const float3 error) const -> float { return 1.0F / (1.0F + metal::length_squared(error) * doubt); }

    [[gnu::always_inline]] auto cost(const float2 motion) const -> float {
        const auto error = errors<2>(motion);
        return Patch::mean<2>([&](const int2 spot) {
            const float3 missed = error(spot);
            return metal::length_squared(missed) * trust(missed);
        });
    }

    [[gnu::always_inline]] auto measured(const float2 motion) const -> metal::float2x3 {
        const auto error = errors<1>(motion);
        return Patch::mean([&](const int2 spot) {
            const float3 missed = error(spot);
            const metal::float2x3 change = slope(spot);
            const float3 information(metal::length_squared(change[0]), metal::dot(change[0], change[1]), metal::length_squared(change[1]));
            return metal::float2x3(information, float3(missed * change, 1.0F)) * trust(missed);
        });
    }

    [[gnu::always_inline]] auto refined(const float2 start, const float2 prior, const uint steps) const -> float3 {
        const float3 motion = fold(
            Steps<imaging_flow_most_steps>(steps),
            float3(start, MAXFLOAT),
            [&](const uint, const float3 held) {
                const metal::float2x3 normal = measured(held.xy);
                const float2 diagonal = normal[0].xz + noise;
                const float2 wanted = noise * (prior - held.xy) - normal[1].xy;
                const float2 step = (diagonal.yx * wanted - normal[0].y * wanted.yx) / metal::max(diagonal.x * diagonal.y - normal[0].y * normal[0].y, FLT_MIN);
                const float2 taken = step * metal::min(1.0F, float(patch_radius) / metal::max(metal::length(step), FLT_MIN));
                return float3(held.xy + taken, metal::length(taken));
            },
            [](const float3 held) { return held.z > settled_step; });
        const metal::float2x3 normal = measured(motion.xy);
        const float2 spread = 0.5F * float2(normal[0].x + normal[0].z, normal[0].x - normal[0].z);
        const float least = metal::max(spread.x - metal::length(float2(spread.y, normal[0].y)), 0.0F);
        return float3(motion.xy, normal[1].z * least / metal::max(least + noise, FLT_MIN));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto matched(const metal::texture2d<float> reference, const metal::texture2d<float> target, const metal::texture2d<float> coarse, const Imaging_flow settings, const uint2 id) -> float4 {
    struct Choice {
        float2 motion;
        float cost;
        float rival;
    };

    const Patch patch{collected<uint(window_side * window_side)>([&](const uint tap) __attribute__((always_inline)) {
        return half3(metal::sqrt(metal::max(reference.read(edge_texels, int2(id), int2(int(tap) % window_side, int(tap) / window_side) - patch_radius - 1).rgb, 0.0F)));
    })};
    const Matcher matcher = Matcher::over(target, patch, shading::sample_position(id), settings);
    const float guide = metal::dot(patch.lightness(int2(0)), 1.0F / 3.0F);
    const bool coarsest = metal::is_null_texture(coarse);
    const float2 scale = coarsest ? float2(1.0F) : float2(texture_extent(reference)) / float2(texture_extent(coarse));
    const float2 above = matcher.at / scale;
    const auto stored = [&](const int2 step) {
        const int2 texel = int2(above) + step;
        const float4 held = coarsest ? float4(0.0F, 0.0F, 0.0F, guide) : coarse.read(shading::flow_nearest, texel);
        const float likeness = (held.w - guide) / settings.outlier;
        return float3(held.xy * scale, metal::exp(-metal::length_squared(float2(texel) + 0.5F - above)) * (held.z + FLT_EPSILON) / (1.0F + likeness * likeness));
    };
    const float3 mean = fold(Steps<9U>(), float3(0.0F), [&](const uint tap, const float3 held) {
        const float3 near = stored(int2(int(tap % 3U), int(tap / 3U)) - 1);
        return held + float3(near.xy, 1.0F) * near.z;
    });
    const float2 prior = mean.xy / metal::max(mean.z, FLT_MIN);
    const Choice best = fold(Steps<4U>(), Choice{prior, matcher.cost(prior), INFINITY}, [&](const uint index, const Choice held) {
        const int2 heading(int(index == 0U) - int(index == 1U), int(index == 2U) - int(index == 3U));
        const float2 candidate = stored(heading * candidate_step).xy;
        const auto compared = [&] {
            const float cost = matcher.cost(candidate) + matcher.noise * metal::length_squared(candidate - prior);
            const bool apart = metal::distance(candidate, held.motion) > rival_distance;
            return cost < held.cost ? Choice{candidate, cost, apart ? held.cost : held.rival} : Choice{held.motion, held.cost, apart ? metal::min(held.rival, cost) : held.rival};
        };
        return metal::all(candidate == held.motion) ? held : compared();
    });
    const float likeness = (best.cost + matcher.noise) / (best.rival + matcher.noise);
    const float3 refined = matcher.refined(best.motion, prior, settings.steps);
    return float4(refined.xy, refined.z * (1.0F - likeness * likeness), guide);
}

static inline auto agreement(const metal::texture2d<float> forward, const metal::texture2d<float> backward, const Imaging_flow settings, const uint2 id) -> float {
    const float2 motion = forward.read(id).xy;
    const float2 landed = shading::sample_position(id) + motion;
    const float2 returned = backward.sample(shading::flow_linear, landed).xy;
    const float limit = metal::max(settings.tolerance + settings.relative * (metal::length(motion) + metal::length(returned)), FLT_MIN);
    return shading::inside_extent(landed, texture_extent(forward)) ? 1.0F - metal::smoothstep(limit, 2.0F * limit, metal::length(motion + returned)) : 0.0F;
}

}
#endif
