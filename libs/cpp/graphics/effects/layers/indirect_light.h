#pragma once

#include "graphics/scheduling/plan.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_indirect_light_level_limit = 8, effect_indirect_light_ray_limit = 32, effect_indirect_light_step_limit = 32, effect_indirect_light_tile_halvings = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_indirect_light {
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light from which a pixel is a source, 0 for every pixel") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around the threshold over which it eases in") USUAL(0.0F, 1.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its brightness by which a source holds back the light of others. 0 glows as gas does, brighter the deeper it is");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity by which the picture holds light back. 0 for a picture without holes, which would be one wall");
    float reach PARAMETER(parameter_unit_pixel, 1.0F, INFINITY, "Distance light travels. Infinite for the whole picture") USUAL(16.0F, 2048.0F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light lost along a pixel of its way as an exponent, 0 for clear air") USUAL(0.0F, 0.1F);
    packed_float3 tint TINT("Factor on the light that arrives");
    packed_float3 surroundings PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light that comes in from beyond the reach where nothing stands in its way") USUAL(0.0F, 1.0F);
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture's own light that what stands in the way holds back from it");
    float surface PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that takes the color of what it falls on. 0 for dust in the air, 1 for paint");
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that shows where the picture is clear");
    float elevation PARAMETER(parameter_unit_radian, 0.01F, 1.57079633F, "Angle above the picture at which light meets its relief") USUAL(0.2F, 1.2F);
    shading_color_encoding source MEANING("How the picture is stored");
    shading_color_encoding destination MEANING("How the result is stored");
    uint32_t spacing PARAMETER(parameter_unit_pixel, 1, 64, "Pixels between the places light is gathered at") USUAL(1, 4);
    float interval PARAMETER(
        parameter_unit_pixel, 0.0F, __FLT_MAX__, "Longest first piece of a ray. A source narrower than twice this can fall between two rays and flicker as it moves. 0 for the spacing")
        USUAL(0.0F, 8.0F);
    uint32_t levels PARAMETER(parameter_unit_one, 0, effect_indirect_light_level_limit, "Most times rays divide on their way out, 0 for as many as the reach takes") USUAL(0, 6);
    uint32_t rays PARAMETER(parameter_unit_one, 1, effect_indirect_light_ray_limit, "Directions around a pixel where a view gathers light with no pass before it") USUAL(8, 32);
    uint32_t steps PARAMETER(parameter_unit_one, 1, effect_indirect_light_step_limit, "Reads along each of them") USUAL(4, 32);

#ifdef __METAL_VERSION__
    auto matter(float4 color, float share = 1.0F, float wall = 0.0F, float own = 0.0F) const -> float4;
    auto joined(float4 base, float4 arriving, float own) const -> float4;
#endif
} effect_indirect_light;

typedef enum __attribute__((enum_extensibility(closed))) effect_indirect_light_role : uint32_t {
    effect_indirect_light_role_scene MEANING("Picture whose bright parts shed light and which receives it"),
    effect_indirect_light_role_sources MEANING("Share of its light each pixel sheds, in red"),
    effect_indirect_light_role_walls MEANING("Share of light each pixel holds back, in red"),
    effect_indirect_light_role_normals MEANING("Unit normals of what the light falls on, toward the right, down and out of the picture"),
    effect_indirect_light_role_matter MEANING("Light a pixel gives off across its width, and the share of light it holds back in alpha"),
    effect_indirect_light_role_light MEANING("Light that arrives, and the share of directions that something stands in, in alpha"),
    effect_indirect_light_role_picture MEANING("The picture in that light")
} effect_indirect_light_role;

typedef struct effect_indirect_light_level {
    float spacing MEANING("Pixels between the probes of the level");
    float start MEANING("Pixels from a probe at which its rays begin");
    float end;
    float falloff;
    uint32_t side MEANING("Blocks along each side of the picture of rays, one block for each direction");
} effect_indirect_light_level;

static_assert(sizeof(effect_indirect_light) == 92U && alignof(effect_indirect_light) == 4U);
static_assert(__builtin_offsetof(effect_indirect_light, tint) == 24U && __builtin_offsetof(effect_indirect_light, source) == 64U && __builtin_offsetof(effect_indirect_light, rays) == 84U);
static_assert(sizeof(effect_indirect_light_level) == 20U && alignof(effect_indirect_light_level) == 4U);

// --- [PRESETS]

PRESET effect_indirect_light effect_indirect_light_glow = {
    .threshold = 0.55F, .knee = 0.25F, .shade = 1.0F, .reach = 256.0F, .falloff = 0.01F, .tint = {1.0F, 1.0F, 1.0F}, .spill = 1.0F, .elevation = 0.6F, .spacing = 2U, .rays = 16U, .steps = 16U
};

PRESET effect_indirect_light effect_indirect_light_neon = {
    .threshold = 0.8F, .knee = 0.2F, .shade = 1.0F, .reach = INFINITY, .falloff = 0.001F, .tint = {1.0F, 1.0F, 1.0F}, .surface = 1.0F, .elevation = 0.35F, .spacing = 1U, .rays = 32U, .steps = 32U
};

PRESET effect_indirect_light effect_indirect_light_bounce = {
    .shade = 1.0F, .opacity = 1.0F, .reach = 28.0F, .falloff = 0.04F, .tint = {0.35F, 0.35F, 0.35F}, .occlusion = 0.45F, .surface = 1.0F, .elevation = 0.6F, .spacing = 2U, .rays = 8U, .steps = 4U
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] size_t effect_indirect_light_plan(
    const effect_indirect_light* _Nonnull light, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [MATTER]

inline auto effect_indirect_light::matter(const float4 color, const float share, const float wall, const float own) const -> float4 {
    const float coverage = association(color.a);
    const float3 light = share * bright_light(color.rgb, threshold * coverage, knee * coverage);
    const float bright = metal::saturate(channel_range(light).y / coverage);
    const float open = 1.0F - metal::saturate(opacity * (color.a - own) / coverage);
    const float clear = 1.0F - metal::saturate(wall);
    return float4(light * (1.0F - (1.0F - bright) * open * clear), 1.0F - (1.0F - coverage * (1.0F - (1.0F - shade * bright) * open)) * clear);
}

static inline auto indirect_light_crossed(const float4 matter, const float length, const float falloff) -> float4 {
    constexpr float faint = 0x1p-10F;
    const float held = metal::saturate(matter.a);
    const auto through = [&] {
        const float gain = held < faint ? 1.0F + held * (0.5F + held / 3.0F) : -metal::log(1.0F - held) / held;
        const float density = gain * held;
        return float4(matter.rgb * (gain * length * exprel(-(density + falloff) * length)), metal::exp(-density * length));
    };
    return held == 1.0F ? float4(matter.rgb, 0.0F) : through();
}

static inline auto indirect_light_behind(const float4 nearer, const float4 farther) -> float4 { return float4(nearer.rgb + nearer.a * farther.rgb, nearer.a * farther.a); }

// --- [JOINING]

inline auto effect_indirect_light::joined(const float4 base, const float4 arriving, const float own) const -> float4 {
    const float3 color = metal::saturate(unpremultiply(base).rgb);
    const float3 received = float3(tint) * arriving.rgb * metal::mix(float3(1.0F), color, surface) * metal::mix(base.a, 1.0F, spill);
    return float4(base.rgb * (1.0F - occlusion * arriving.a * (1.0F - own)) + received, base.a);
}

// --- [VIEWS]

template <typename Tap>
[[gnu::always_inline]] static inline auto indirect_light_around(const effect_indirect_light light, const float turn, const Tap tap) -> float4 {
    const Steps<effect_indirect_light_ray_limit> rays(light.rays);
    const Steps<effect_indirect_light_step_limit> steps(light.steps);
    const float width = light.reach / float(metal::max(steps.count, 1U));
    const auto traced = [&](const float2 heading) {
        const float4 clear(0.0F, 0.0F, 0.0F, 1.0F);
        const auto stepped = [&](const uint step, const float4 held) {
            const float4 crossed = indirect_light_crossed(tap(heading * width * (float(step) + 0.5F)), width, light.falloff);
            return indirect_light_behind(held, float4(crossed.rgb * metal::exp(-light.falloff * width * float(step)), crossed.a));
        };
        return fold(steps, clear, stepped, [](const float4 held) { return held.a > 0.001F; });
    };
    const float4 gathered = fold(rays, float4(0.0F), [&](const uint ray, const float4 held) { return held + traced(bearing(math_tau * (float(ray) + turn) / float(rays.count))); });
    const float4 mean = gathered / float(metal::max(rays.count, 1U));
    return float4(mean.rgb + mean.a * float3(light.surroundings), 1.0F - mean.a);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_indirect_light& light, const Layer_site<Layer> at) -> float4 {
    const float4 base = at.site.linear(at.center());
    const auto matter = [&](const float2 offset) { return light.matter(at.site.linear(at.tap(offset)), 1.0F, 0.0F, base.a); };
    return at.site.shown(light.joined(base, indirect_light_around(light, at.site.draw(), matter), 0.0F));
}
#endif
