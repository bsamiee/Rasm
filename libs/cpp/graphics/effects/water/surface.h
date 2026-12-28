#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum {
    effect_water_most_bands = 6,
    effect_water_band_planes = 2,
    effect_water_most_rings = 8,
    effect_water_most_lamps = 16,
    effect_water_most_depths = 8,
    effect_water_gathered_points = 2,
    effect_water_foam_half_life = 8192,
    effect_water_foam_gone = 65535
};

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
    float tile MEANING("Side of the square all of them repeat over, in meters, 0 for water that does not");
    float whitecaps MEANING("Mean share covered by whitecaps beyond the last foam ring");
} effect_water_bands;

typedef struct SUBJECT(form) effect_water_window {
    packed_float2 center PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Middle of the region across x and z");
    float size PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of the first ring. Each further one is twice as wide around the same middle") USUAL(20.0F, 500.0F);
    uint32_t rings PARAMETER(parameter_unit_one, 0, effect_water_most_rings, "Planes of the region, 0 for none");
} effect_water_window;

typedef struct SUBJECT(form) effect_water_ripples {
    packed_float2 corner PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Place across x and z where the heights start");
    packed_float2 size PARAMETER(
        parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way from there to where they end. Below 0 along an axis the heights run against, as in a scene whose second axis points the other way");
    float highest PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Greatest height given, up or down. A crest above it is cut from a low view") USUAL(0.0F, 0.1F);
} effect_water_ripples;

// --- [GATHERED_LIGHT]

typedef struct SUBJECT(light) effect_water_gathering {
    packed_float2 center PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Middle of the square across x and z, where the water does not repeat");
    float size PARAMETER(
        parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of the square that gathers light. 0 follows the visible bed on open water or the repeating tile without local ripples on tiled water")
        USUAL(0.0F, 200.0F);
    float deepest PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Depth of the last plane its light is kept at, 0 for that of the bed. Below it the light stays as it is there") USUAL(0.0F, 20.0F);
    uint32_t cells PARAMETER(parameter_unit_one, 0, 2048, "Cells of light along a side of that square. 0 for light as even as under still water") USUAL(256, 1024) SUBJECT(quality);
    uint32_t depths PARAMETER(parameter_unit_one, 0, effect_water_most_depths, "Planes between the surface and the deepest, closer to each other near the surface") USUAL(2, 6) SUBJECT(quality);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which blue is bent farther than green, and red less") USUAL(0.0F, 0.05F);
} effect_water_gathering;

typedef struct effect_water_beam {
    uint32_t lamp MEANING("Lamp whose light is followed down, counted from 1. 0 for none");
    uint32_t axis MEANING("Axis a pass softens along");
} effect_water_beam;

// --- [PICTURE]

typedef enum __attribute__((enum_extensibility(closed))) effect_water_role : uint32_t {
    effect_water_role_picture MEANING("The scene with the water in it"),
    effect_water_role_scene MEANING("Light of the scene and its sky, premultiplied and linear, which the caller gives. Without it the surroundings stand behind the water"),
    effect_water_role_depth MEANING("Depth of the scene, coded as the view states. Without it the water lies over a bed at the stated depth"),
    effect_water_role_waves MEANING("Two planes for each band, as simulation_ocean_role_waves holds them. Without them the water is level"),
    effect_water_role_foam MEANING("A plane for each ring of the window. Age of the foam on the water, as simulation_foam_role_age holds it"),
    effect_water_role_sunlight MEANING("Share of the light of the distant lamps, the sun or the moon, that reaches each pixel, as effect_sky_role_sunlight holds it"),
    effect_water_role_surroundings MEANING("Light around the scene past the edges of the picture, as shading_light_environment.radiance holds it. A photographic studio without it"),
    effect_water_role_whole MEANING("Light of the whole picture at any size, which the water in a tile of it mirrors. Smaller levels make it finer and cheaper"),
    effect_water_role_whole_depth MEANING("Depth of the whole picture, for the same. Where the scene has a depth, the water mirrors the tile alone until this is given as well"),
    effect_water_role_ripples
    MEANING("Volume one cell deep with heights in meters in its first value, which ride on the waves. Rings from a finger, an oar or a hull, as simulation_waves_field_read gives them"),
    effect_water_role_gathered
    MEANING("Light of the first distant lamp under the water over that under still water, a plane for each depth. A place in a plane is where its ray enters still water. Given, it is not made anew")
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
    float horizon PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Angle under the highest crests, as a sine, at which far water fades into the sky") USUAL(0.0F, 0.02F);
} effect_water_look;

typedef struct SUBJECT(light) effect_water_scene {
    effect_water_look look;
    effect_water_bands bands MEANING("The bands of the waves given. A count of 0 lays the water level");
    effect_water_window window MEANING("Region the foam given covers, as simulation_foam_window answers it");
    effect_water_ripples ripples MEANING("Region the ripples given cover");
    effect_water_gathering gathering MEANING("How the waves gather the light of the first distant lamp into nets on the bed and shafts above it");
    shading_camera_view view MEANING("Camera with y up, in meters. An eye under the level looks from under water");
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it, as shading_camera_part makes them. A width of 0 where it is whole");
    shading_light_environment surroundings MEANING("Turn and gain of the light past the edges of the picture");
#ifdef __METAL_VERSION__
    constant shading_light* lamps;
#else
    const shading_light* _Nullable lamps MEANING("Sun, moon and lamps");
#endif
    uint32_t lamp_count COUNTS("lamps");
    float level PARAMETER(parameter_unit_meter, -100000.0F, 100000.0F, "Height of the still water");
    uint32_t steps PARAMETER(parameter_unit_one, 1, 128, "Steps a ray takes to the relief, and a reflection through the scene. More keep far crests whole") USUAL(12, 48);
    uint32_t samples PARAMETER(parameter_unit_one, 1, 32, "Steps a ray takes through the water") USUAL(4, 12);
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_water_scene;

static_assert(sizeof(effect_water_bands) == 144U && alignof(effect_water_bands) == 4U && sizeof(effect_water_window) == 16U && sizeof(effect_water_ripples) == 20U);
static_assert(sizeof(effect_water_gathering) == 28U && alignof(effect_water_gathering) == 4U && sizeof(effect_water_beam) == 8U);
static_assert(__builtin_offsetof(effect_water_bands, slopes) == 48U && __builtin_offsetof(effect_water_bands, finer) == 120U);
static_assert(sizeof(effect_water_look) == 88U && alignof(effect_water_look) == 4U && __builtin_offsetof(effect_water_look, bed) == 36U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Share of the water that foam of an age covers, from 0 to 1. An age counts half lives since foam there was whole, in steps of effect_water_foam_half_life") static inline float
effect_water_foam_share(const uint32_t age) {
    return age < effect_water_foam_gone ? __builtin_expf(STATIC_CAST(float, age) * (-0.6931472F / STATIC_CAST(float, effect_water_foam_half_life))) : 0.0F;
}

MEANING("Age of foam that covers a share of the water") static inline uint32_t effect_water_foam_age(const float share) {
    const float age = share > 0.0F ? 0.5F - 1.442695F * STATIC_CAST(float, effect_water_foam_half_life) * __builtin_logf(share) : STATIC_CAST(float, effect_water_foam_gone);
    return age < STATIC_CAST(float, effect_water_foam_gone) ? STATIC_CAST(uint32_t, age) : effect_water_foam_gone;
}

#ifndef __METAL_VERSION__

[[gnu::nothrow]]
MEANING("Passes that follow light down through the waves and draw the water into a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for water it cannot draw")
size_t effect_water_plan(const effect_water_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Water_relief {
    metal::float2x4 planes MEANING("Displacement and shear, then the slope and the stretch along x and along z, as the bands hold them");

    auto displacement() const -> float3 { return planes[0].xyz; }

    MEANING("Upward area a square meter of still water has as it moves, along each axis") auto facing() const -> float3 {
        const float4 rates = planes[1];
        return metal::cross(float3(planes[0].w, rates.y, 1.0F + rates.w), float3(1.0F + rates.z, rates.x, planes[0].w));
    }

    auto normal() const -> float3 { return safe_normalize(facing()); }

    auto squeeze() const -> float {
        const float2 stretch = planes[1].zw;
        return metal::length(float2(0.5F * (stretch.x - stretch.y), planes[0].w)) - 0.5F * (stretch.x + stretch.y);
    }
};

struct Water_surface {
    metal::texture2d_array<float> waves;
    effect_water_bands bands;
    metal::texture3d<float> ripples = {};
    effect_water_ripples region = {};

    static auto resolved(const float footprint, const float texel) -> float { return 1.0F - metal::smoothstep(0.65F, 3.6F, footprint / texel); }

    // --- [WAVES]

    template <typename Held, typename Add>
    [[gnu::always_inline]] auto over(const float footprint, const Held start, const Add add) const -> Held {
        const uint count = metal::is_null_texture(waves) ? 0U : bands.count;
        return fold(Steps<effect_water_most_bands>(count), start, [&](const uint band, const Held held) { return add(held, band, resolved(footprint, bands.sizes[band] / float(waves.get_width()))); });
    }

    MEANING("Meters above and below the level that hold the relief") auto tallest() const -> float {
        const auto add = [&](const uint band, const float held) { return held + bands.heights[band] * bands.heights[band]; };
        return 0.001F + region.highest + 4.5F * metal::sqrt(fold(Steps<effect_water_most_bands>(bands.count), 0.0F, add));
    }

    MEANING("Deviation of the slopes the relief holds") auto steepness() const -> float {
        return metal::sqrt(fold(Steps<effect_water_most_bands>(bands.count), 0.0F, [&](const uint band, const float held) { return held + bands.slopes[band].x + bands.slopes[band].y; }));
    }

    // --- [RELIEF]

    auto relief(const float2 origin, const float footprint, const bool sloped = true) const -> Water_relief {
        constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
        constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto place = [&](const float2 at) { return (at - float2(region.corner)) / float2(region.size); };
        const auto texel = [&]() __attribute__((always_inline)) { return metal::abs(region.size.x) / float(ripples.get_width()); };
        const float carried = !metal::is_null_texture(ripples) && metal::all(place(origin) >= 0.0F && place(origin) <= 1.0F) ? resolved(footprint, texel()) : 0.0F;
        const auto rippled = [&] {
            const auto height = [&](const float2 at) { return ripples.sample(smooth, float3(place(at), 0.5F), metal::level(0.0F)).r; };
            const float2 slope = sloped ? central_difference(height, origin, texel()) / (2.0F * texel()) : float2(0.0F);
            return carried * metal::float2x4(float4(0.0F, height(origin), 0.0F, 0.0F), float4(slope, 0.0F, 0.0F));
        };
        return {over(footprint, carried > 0.0F ? rippled() : metal::float2x4(0.0F), [&](const metal::float2x4 held, const uint band, const float share) {
            const auto plane = [&](const uint at) { return waves.sample(tiled, origin / bands.sizes[band], effect_water_band_planes * band + at, metal::level(0.0F)); };
            return share > 0.0F ? held + share * metal::float2x4(plane(0U), sloped ? plane(1U) : float4(0.0F)) : held;
        })};
    }

    auto raised(const float2 origin, const float footprint) const -> float3 { return relief(origin, footprint, false).displacement(); }

    auto hidden(const float footprint) const -> float3 {
        return over(footprint, float3(bands.finer), [&](const float3 held, const uint band, const float share) { return held + (1.0F - share * share) * float3(bands.slopes[band]); });
    }

    auto origin(const float2 place, const float footprint) const -> float2 {
        return fold(Steps<3U>(), place, [&](const uint, const float2 held) { return place - raised(held, footprint).xz; });
    }
};

struct Water_net {
    constant effect_water_scene* water;
    float2 corner;
    float side;
    bool repeats;

    static auto of(constant effect_water_scene& water) -> Water_net {
        const effect_water_gathering held = water.gathering;
        const bool repeats = held.size <= 0.0F;
        const float side = repeats ? water.bands.tile : held.size;
        return {&water, repeats ? float2(0.0F) : float2(held.center) - 0.5F * side, side, repeats};
    }

    // --- [PLANES]

    auto texel() const -> float { return side / float(water->gathering.cells); }

    auto deepest() const -> float { return water->gathering.deepest > 0.0F ? water->gathering.deepest : water->look.depth; }

    auto depth(const uint plane) const -> float {
        const float share = float(plane + 1U) / float(water->gathering.depths);
        return deepest() * share * share;
    }

    // --- [CELLS]

    auto cell(const int2 at) const -> int2 {
        const int cells = int(water->gathering.cells);
        return repeats ? (at % cells + cells) % cells : at;
    }

    auto holds(const int2 at) const -> bool { return metal::all(at >= 0 && at < int(water->gathering.cells)); }

    // --- [LIGHT]

    MEANING("Light at a point over that under still water, where its lamp stands this way as seen under water. Where a pixel is wider than a cell its nets even out") auto light(
        const metal::texture2d_array<float> planes, const float3 point, const float3 toward, const float width) const -> float3 {
        constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
        constexpr float grazing = 0.1F;
        constexpr float rim = 0.125F;
        const float under = metal::max(water->level - point.y, 0.0F);
        const float2 share = (point.xz + toward.xz * (under / metal::max(toward.y, grazing)) - corner) / side;
        const float2 inward = metal::min(share, 1.0F - share);
        const float held = (repeats ? 1.0F : metal::smoothstep(0.0F, rim, metal::min(inward.x, inward.y))) * Water_surface::resolved(width, 2.0F * texel());
        const auto thrown = [&] {
            const float count = float(water->gathering.depths);
            const float place = count * metal::min(metal::sqrt(under / deepest()), 1.0F) - 1.0F;
            const float low = metal::floor(place);
            const auto plane = [&](const float index) { return index >= 0.0F ? planes.sample(tiled, share, uint(metal::min(index, count - 1.0F)), metal::level(0.0F)).rgb : float3(1.0F); };
            return metal::mix(float3(1.0F), metal::mix(plane(low), plane(low + 1.0F), place - low), held);
        };
        return held > 0.0F && metal::all(metal::isfinite(share)) ? thrown() : float3(1.0F);
    }
};

struct Water_window {
    effect_water_window held;
    float tile;

    auto size(const uint ring) const -> float { return held.size * metal::exp2(float(ring)); }

    auto folded(const float2 place) const -> float2 { return tile > 0.0F ? place - tile * metal::rint((place - float2(held.center)) / tile) : place; }

    auto ring(const float2 place) const -> uint {
        const float2 beside = metal::abs(place - float2(held.center));
        return uint(metal::ceil(metal::max(metal::log2(2.0F * metal::max(beside.x, beside.y) / held.size), 0.0F)));
    }

    // --- [CELLS]

    auto place(const uint2 cell, const uint ring, const uint side) const -> float2 { return float2(held.center) + ((float2(cell) + 0.5F) / float(side) - 0.5F) * size(ring); }

    auto cell(const float2 place, const uint ring, const uint side) const -> float2 { return ((place - float2(held.center)) / size(ring) + 0.5F) * float(side) - 0.5F; }

    auto age(const metal::texture2d_array<uint, metal::access::read> ages, const int2 cell, const uint ring) const -> uint {
        const int side = int(ages.get_width());
        return ages.read(uint2(tile > 0.0F ? (cell + side) % side : metal::clamp(cell, 0, side - 1)), ring).r;
    }

    auto foam(const metal::texture2d_array<uint, metal::access::read> ages, const float2 origin) const -> float {
        const float2 place = folded(origin);
        const uint found = ring(place);
        const auto covered = [&] {
            const float2 at = cell(place, found, ages.get_width());
            const float2 first = metal::floor(at);
            const auto share = [&](const int across, const int down) { return effect_water_foam_share(age(ages, int2(first) + int2(across, down), found)); };
            const float2 sides = metal::mix(float2(share(0, 0), share(0, 1)), float2(share(1, 0), share(1, 1)), at.x - first.x);
            return metal::mix(sides.x, sides.y, at.y - first.y);
        };
        return !metal::is_null_texture(ages) && found < held.rings ? covered() : 0.0F;
    }
};

#endif
