#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#else
#include <stddef.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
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
    shading_color_encoding source SUPPLIED("How the picture is stored");
    shading_color_encoding destination SUPPLIED("How the result is stored");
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

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t effect_indirect_light_plan(
    const effect_indirect_light* _Nonnull light, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MATTER]

inline auto effect_indirect_light::matter(const float4 color, const float share, const float wall, const float own) const -> float4 {
    const float coverage = association(color.a);
    const float3 light = share * bright_light(color.rgb, threshold * coverage, knee * coverage);
    const float bright = metal::saturate(channel_range(light).y / coverage);
    const float open = 1.0F - metal::saturate(opacity * (color.a - own) / coverage);
    const float clear = 1.0F - metal::saturate(wall);
    return float4(light * (1.0F - (1.0F - bright) * open * clear), 1.0F - (1.0F - coverage * (1.0F - (1.0F - shade * bright) * open)) * clear);
}

static inline auto indirect_light_behind(const float4 nearer, const float4 farther) -> float4 { return float4(nearer.rgb + nearer.a * farther.rgb, nearer.a * farther.a); }

static inline auto indirect_light_crossed(const float4 light, const float4 matter, const float length, const float falloff, const float attenuation) -> float4 {
    constexpr float faint = 0x1p-10F;
    const float held = metal::saturate(matter.a);
    const auto through = [&] {
        const float gain = held < faint ? 1.0F + held * (0.5F + held / 3.0F) : -metal::log(1.0F - held) / held;
        const float density = gain * held;
        return float4(matter.rgb * (gain * length * exprel(-(density + falloff) * length)), metal::exp(-density * length));
    };
    const float4 passed = held == 1.0F ? float4(matter.rgb, 0.0F) : through();
    return indirect_light_behind(light, float4(passed.rgb * metal::exp(-attenuation), passed.a));
}

// --- [JOINING]

inline auto effect_indirect_light::joined(const float4 base, const float4 arriving, const float own) const -> float4 {
    const float3 color = metal::saturate(unpremultiply(base).rgb);
    const float3 received = float3(tint) * arriving.rgb * metal::mix(float3(1.0F), color, surface) * metal::mix(base.a, 1.0F, spill);
    return float4(base.rgb * (1.0F - occlusion * arriving.a * (1.0F - own)) + received, base.a);
}

// --- [VIEWS]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_indirect_light& light, const Layer_site<Layer> at) -> float4 {
    const float4 base = at.site.linear(at.center());
    const auto matter = [&](const float2 offset) { return light.matter(at.site.linear(at.tap(offset)), 1.0F, 0.0F, base.a); };
    const Steps<effect_indirect_light_ray_limit> rays(light.rays);
    const Steps<effect_indirect_light_step_limit> steps(light.steps);
    const float width = light.reach / float(metal::max(steps.count, 1U));
    const float turn = at.site.draw();
    const auto traced = [&](const float2 heading) {
        const auto stepped = [&](const uint step, const float4 held) {
            return indirect_light_crossed(held, matter(heading * width * (float(step) + 0.5F)), width, light.falloff, light.falloff * width * float(step));
        };
        return fold(steps, float4(0.0F, 0.0F, 0.0F, 1.0F), stepped, [](const float4 held) { return held.a > 0.001F; });
    };
    const float4 gathered = fold(rays, float4(0.0F), [&](const uint ray, const float4 held) { return held + traced(bearing(math_tau * (float(ray) + turn) / float(rays.count))); });
    const float4 mean = gathered / float(metal::max(rays.count, 1U));
    return at.site.shown(light.joined(base, float4(mean.rgb + mean.a * float3(light.surroundings), 1.0F - mean.a), 0.0F));
}

#endif
