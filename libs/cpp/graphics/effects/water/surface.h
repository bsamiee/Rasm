#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_water_most_bands = 6, effect_water_band_planes = 2, effect_water_most_rings = 8, effect_water_most_lamps = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [WAVES]

typedef struct effect_water_bands {
    float sizes MEANING("Side of the square each band of waves repeats over, in meters, longest first")[effect_water_most_bands];
    float heights MEANING("Deviation of the height in each band, in meters")[effect_water_most_bands];
    packed_float3 slopes MEANING("Variance of the slopes along x and along z in each band, then what the two share")[effect_water_most_bands];
    packed_float3 finer MEANING("The same for the waves too short for every band");
    uint32_t count MEANING("Bands in use, 0 where nothing has chosen them");
} effect_water_bands;

typedef struct SUBJECT(form) effect_water_window {
    packed_float2 center PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Middle of the region across x and z");
    float size PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of the first ring. Each further one is twice as wide around the same middle") USUAL(20.0F, 500.0F);
    uint32_t rings PARAMETER(parameter_unit_one, 0, effect_water_most_rings, "Planes of the region, 0 for none");
} effect_water_window;

// --- [PICTURE]

typedef enum __attribute__((enum_extensibility(closed))) effect_water_role : uint32_t {
    effect_water_role_picture MEANING("The scene with the water in it"),
    effect_water_role_scene MEANING("Light of the scene and its sky, premultiplied and linear, which the caller gives. Without it the surroundings stand behind the water"),
    effect_water_role_depth MEANING("Depth of the scene, coded as the view states. Without it the water lies over a bed at the stated depth"),
    effect_water_role_waves MEANING("Two planes for each band, as simulation_ocean_role_waves holds them. Without them the water is level"),
    effect_water_role_foam MEANING("A plane for each ring of the window. Share of the water under foam, from 0 to 1, as simulation_foam_role_cover holds it"),
    effect_water_role_sunlight MEANING("Share of the light of the lamps that reaches each pixel, as effect_sky_role_sunlight holds it"),
    effect_water_role_surroundings MEANING("Light around the scene past the edges of the picture, as metal_environment.radiance holds it. A photographic studio without it"),
    effect_water_role_whole MEANING("Light of the whole picture with every level, which the water in a tile of it mirrors"),
    effect_water_role_whole_depth MEANING("Depth of the whole picture, for the same")
} effect_water_role;

typedef struct SUBJECT(light) effect_water_look {
    packed_float3 color COLOR("Color of deep water under an even sky, seen from straight above");
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Loss of light along a meter of water. Clear sea takes 0.27, 0.057 and 0.01") USUAL(0.01F, 1.0F);
    float asymmetry PARAMETER(parameter_unit_one, -0.95F, 0.95F, "Lean of light scattered in the water. Higher ones light crests between the eye and the sun") USUAL(0.3F, 0.8F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction. 1.333 for fresh water, 1.34 for the sea");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness beside that of the ripples no wave holds") USUAL(0.0F, 0.2F);
    packed_float3 bed COLOR("Color of the ground under the water, where no scene shows it");
    float depth PARAMETER(parameter_unit_meter, 0.01F, __FLT_MAX__, "Depth of that ground");
    packed_float3 foam COLOR("Color of fresh foam");
    float foam_coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the water foam covers where it is densest");
    float foam_scale PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Width of the holes that open in old foam") USUAL(0.05F, 1.0F);
    float foam_relief PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness of fresh foam") USUAL(0.0F, 0.1F);
    packed_float2 breaking PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Squeeze of the surface at which a crest whitens and is white") USUAL(0.2F, 1.0F);
    float horizon PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sine of the angle under the horizon at which water fades into the sky") USUAL(0.0F, 0.05F);
} effect_water_look;

typedef struct effect_water_frame {
    metal_environment surroundings;
    shading_camera_view view;
    shading_camera_view seen MEANING("Camera of the picture the water mirrors, this one or the whole it is a tile of");
    effect_water_look look;
    effect_water_bands bands;
    effect_water_window window;
    float level;
    float tallest MEANING("Meters above and below the level that hold the relief");
    uint32_t steps;
    uint32_t samples;
    uint32_t lamps;
    shading_color_encoding encoding;
} effect_water_frame;

static_assert(sizeof(effect_water_bands) == 136U && alignof(effect_water_bands) == 4U && sizeof(effect_water_window) == 16U);
static_assert(__builtin_offsetof(effect_water_bands, slopes) == 48U && __builtin_offsetof(effect_water_bands, finer) == 120U);
static_assert(sizeof(effect_water_look) == 88U && alignof(effect_water_look) == 4U && __builtin_offsetof(effect_water_look, bed) == 36U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET effect_water_look effect_water_look_sea = {
    .color = {0.008F, 0.065F, 0.085F},
    .absorption = {0.27F, 0.057F, 0.01F},
    .asymmetry = 0.8F,
    .ior = 1.34F,
    .bed = {0.32F, 0.28F, 0.2F},
    .depth = 80.0F,
    .foam = {0.9F, 0.92F, 0.93F},
    .foam_coverage = 0.6F,
    .foam_scale = 0.35F,
    .foam_relief = 0.02F,
    .breaking = {0.35F, 0.9F},
    .horizon = 0.01F
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

typedef struct SUBJECT(light) effect_water_scene {
    effect_water_look look;
    effect_water_bands bands MEANING("The bands of the waves given. A count of 0 lays the water level");
    effect_water_window window MEANING("Region the foam given covers");
    shading_camera_view view MEANING("Camera with y up, in meters. An eye under the level looks from under water");
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it, as shading_camera_part makes them. A width of 0 where it is whole");
    metal_environment surroundings MEANING("Turn and gain of the light past the edges of the picture");
    const metal_light* _Nullable lamps MEANING("Sun, moon and lamps");
    uint32_t lamp_count PARAMETER(parameter_unit_one, 0, effect_water_most_lamps, "Lamps given");
    float level PARAMETER(parameter_unit_meter, -100000.0F, 100000.0F, "Height of the still water");
    uint32_t steps PARAMETER(parameter_unit_one, 1, 128, "Steps a ray takes to the relief, and a reflection through the scene. More keep far crests whole") USUAL(12, 48);
    uint32_t samples PARAMETER(parameter_unit_one, 1, 32, "Steps a ray takes through the water") USUAL(4, 12);
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_water_scene;

[[gnu::nothrow]] MEANING("One pass that draws water into a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for water it cannot draw") size_t effect_water_plan(
    const effect_water_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Water_relief {
    float3 displacement = float3(0.0F);
    float2 slope = float2(0.0F);
    float3 stretch = float3(0.0F);

    static auto of(const float4 raised, const float4 turned) -> Water_relief { return {raised.xyz, turned.xy, float3(turned.zw, raised.w)}; }

    friend auto operator+(const Water_relief first, const Water_relief second) -> Water_relief {
        return {first.displacement + second.displacement, first.slope + second.slope, first.stretch + second.stretch};
    }

    friend auto operator*(const float share, const Water_relief relief) -> Water_relief { return {share * relief.displacement, share * relief.slope, share * relief.stretch}; }

    auto normal() const -> float3 {
        const float3 along(1.0F + stretch.x, slope.x, stretch.z);
        const float3 across(stretch.z, slope.y, 1.0F + stretch.y);
        return safe_normalize(metal::cross(across, along));
    }

    auto squeeze() const -> float { return metal::length(float2(0.5F * (stretch.x - stretch.y), stretch.z)) - 0.5F * (stretch.x + stretch.y); }
};

struct Water_surface {
    metal::texture2d_array<float> waves;
    effect_water_bands bands;

    template <typename Held, typename Add>
    auto over(const float footprint, const Held start, const Add add) const -> Held {
        constexpr float2 resolved(0.65F, 3.6F);
        const uint count = metal::is_null_texture(waves) ? 0U : bands.count;
        return fold(Steps<effect_water_most_bands>(count), start, [&](const uint band, const Held held) {
            const float share = 1.0F - metal::smoothstep(resolved.x, resolved.y, footprint * float(waves.get_width()) / bands.sizes[band]);
            return add(held, band, share);
        });
    }

    auto plane(const float2 origin, const uint band, const uint at) const -> float4 {
        constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
        return waves.sample(tiled, origin / bands.sizes[band], effect_water_band_planes * band + at, metal::level(0.0F));
    }

    auto raised(const float2 origin, const float footprint) const -> float3 {
        return over(footprint, float3(0.0F), [&](const float3 held, const uint band, const float share) { return share > 0.0F ? held + share * plane(origin, band, 0U).xyz : held; });
    }

    auto relief(const float2 origin, const float footprint) const -> Water_relief {
        return over(footprint, Water_relief{}, [&](const Water_relief held, const uint band, const float share) {
            return share > 0.0F ? held + share * Water_relief::of(plane(origin, band, 0U), plane(origin, band, 1U)) : held;
        });
    }

    auto hidden(const float footprint) const -> float3 {
        return over(footprint, float3(bands.finer), [&](const float3 held, const uint band, const float share) { return held + (1.0F - share * share) * float3(bands.slopes[band]); });
    }

    auto origin(const float2 place, const float footprint) const -> float2 {
        return fold(Steps<3U>(), place, [&](const uint, const float2 held) { return place - raised(held, footprint).xz; });
    }
};

struct Water_window {
    effect_water_window held;

    auto size(const uint ring) const -> float { return held.size * metal::exp2(float(ring)); }

    auto ring(const float2 place) const -> uint {
        const float2 beside = metal::abs(place - float2(held.center));
        return uint(metal::ceil(metal::max(metal::log2(2.0F * metal::max(beside.x, beside.y) / held.size), 0.0F)));
    }

    auto place(const float2 share, const uint ring) const -> float2 { return float2(held.center) + (share - 0.5F) * size(ring); }

    auto read(const metal::texture2d_array<float> planes, const float2 place) const -> float4 {
        constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const uint found = ring(place);
        const bool holds = !metal::is_null_texture(planes) && found < held.rings;
        return holds ? planes.sample(smooth, (place - float2(held.center)) / size(found) + 0.5F, found, metal::level(0.0F)) : float4(0.0F);
    }
};

#endif
