#pragma once

#include "graphics/effects/storm.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) effect_ground_weather_role : uint32_t {
    effect_ground_weather_role_picture MEANING("The scene after the weather"),
    effect_ground_weather_role_scene MEANING("Light of the dry scene, premultiplied, which the caller gives"),
    effect_ground_weather_role_depth MEANING("Depth of the scene, coded as the view states. Without it the ground is level, at the height the scene states"),
    effect_ground_weather_role_whole
    MEANING("Light of the whole picture at any size, which the caller gives for a tile. Smaller levels make it finer and cheaper. Without it wet ground mirrors the tile alone"),
    effect_ground_weather_role_whole_depth MEANING("Depth of the whole picture, coded as its view states, which goes with that light"),
    effect_ground_weather_role_normals MEANING("Unit normals of the scene, y up, which the caller gives. Without them they follow from the depth"),
    effect_ground_weather_role_sky MEANING("Share of the sky each place sees, in red. Without it the sky is open"),
    effect_ground_weather_role_sunlight MEANING("Share of the sun's light that reaches each place, as the sky's picture gives it. Without it nothing stands in its way"),
    effect_ground_weather_role_shelter MEANING("Depth seen along the fall from above, coded as the shelter view states. What lies behind it stays dry"),
    effect_ground_weather_role_cover MEANING("Share of the weather each place takes, in red, which the caller gives"),
    effect_ground_weather_role_surroundings MEANING("Light around the scene past the edges of the picture, as metal_environment.radiance holds it"),
    effect_ground_weather_role_settled MEANING("What lies on each place: how wet its face is, then millimeters of film, of standing water and of snow")
} effect_ground_weather_role;

typedef struct SUBJECT(form) effect_ground_soil {
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Open share of the ground, which darkens as water fills it") USUAL(0.02F, 0.45F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth that has to soak before water runs off") USUAL(0.001F, 0.1F);
    float seepage PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 10000.0F, "Water that drains away through soaked ground. 0 for concrete, 10 for loam, 200 for sand") USUAL(0.0F, 200.0F);
    float roughness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of its grit, which stands out of a thin film or a dusting of snow") USUAL(0.0002F, 0.01F);
    float hollows PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Deviation of its height, whose hollows hold puddles") USUAL(0.0F, 0.02F);
    float spacing PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance from one hollow to the next") USUAL(0.3F, 5.0F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Length of slope above a place whose water runs past it") USUAL(0.5F, 20.0F);
    uint32_t seed SEED("Draw of the hollows");
} effect_ground_soil;

typedef struct SUBJECT(form) effect_ground_snow {
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1.0F, __FLT_MAX__, "Mass of a cubic meter as it lies. 60 fresh, 200 settled, 400 old") USUAL(50.0F, 400.0F);
    packed_float2 repose PARAMETER(parameter_unit_radian, 0.0F, 1.5707963F, "Slope at which it starts to slide, and slope that holds none") USUAL(0.4F, 1.2F);
    float drifting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Snow a strong wind moves from exposed places to the lee, over what fell") USUAL(0.0F, 1.5F);
    float drift PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance from one drift to the next") USUAL(0.5F, 10.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of its depth and of the edge where it ends, which decides how a thaw opens it") USUAL(0.0F, 0.5F);
    float melt_height PARAMETER(parameter_unit_meter, -100000.0F, 100000.0F, "Height below which it has melted. The least for none");
    float feather PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Height over which it thins out above that") USUAL(0.1F, 100.0F);
    packed_float3 color REFLECTANCE("Share of light clean snow sends back");
    float relief PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Slope of its own small waves") USUAL(0.0F, 0.4F);
    float sparkle PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of a facet that flashes, over that of the snow around it") USUAL(0.0F, 10.0F);
    float facets PARAMETER(parameter_unit_per_square_meter, 0.0F, 1.0e8F, "Facets that could flash on a square meter") USUAL(1.0e3F, 1.0e6F);
} effect_ground_snow;

typedef struct SUBJECT(form) effect_ground {
    effect_ground_soil soil;
    effect_ground_snow snow;
    float turbidity PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Light standing water loses along a meter to what it stirred up") USUAL(1.0F, 100.0F);
} effect_ground;

typedef struct SUBJECT(form) effect_ground_light {
    packed_float3 direction PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit direction toward the sun, y up");
    packed_float3 sun PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that a white matte face turned to the sun takes from it alone");
    packed_float3 sky PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value that face takes from the whole sky alone");
} effect_ground_light;

typedef struct effect_ground_spell {
    packed_float2 rain_slant MEANING("Meters the rain crosses along x and z for each meter fallen");
    packed_float2 snow_slant MEANING("The same for its snow");
    packed_float2 blowing MEANING("Way the wind goes along x and z, as long as the share of loose snow it lifts");
    float seconds;
    float rain MEANING("Meters of rain level ground receives each second");
    float snow MEANING("Meters of water that fall on it as snow each second");
    float spots MEANING("Area drops wet each second over that of level ground");
    float drying MEANING("Meters of water the air takes from a wet face each second");
    float air MEANING("Temperature of the air in K");
    float sunshine MEANING("Sunlight on a face turned to the sun, in W/m2");
} effect_ground_spell;

typedef struct effect_ground_weather_frame {
    metal_environment surroundings;
    shading_camera_view view;
    shading_camera_view seen;
    shading_camera_view shelter;
    effect_ground ground;
    effect_ground_light light;
    shading_weather_precipitation fall MEANING("Rainfall of the present spell, which rings the water");
    packed_float2 slant MEANING("Meters what falls now crosses along x and z for each meter fallen");
    float spread MEANING("Deviation of that way over its mean");
    float waves MEANING("Variance of the slope wind gives standing water");
    float level;
    float moment MEANING("Seconds, for the rings of rain");
    uint32_t spells;
    uint32_t steps;
    shading_color_encoding encoding;
} effect_ground_weather_frame;

static_assert(sizeof(effect_ground_soil) == 32U && alignof(effect_ground_soil) == 4U);
static_assert(sizeof(effect_ground_snow) == 56U && alignof(effect_ground_snow) == 4U && __builtin_offsetof(effect_ground_snow, color) == 32U);
static_assert(sizeof(effect_ground) == 92U && sizeof(effect_ground_light) == 36U && sizeof(effect_ground_spell) == 52U);
static_assert(sizeof(effect_ground_weather_frame) == 712U && alignof(effect_ground_weather_frame) == 8U && __builtin_offsetof(effect_ground_weather_frame, ground) == 528U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) effect_ground_weather_scene {
    double time PARAMETER(parameter_unit_second, -__DBL_MAX__, __DBL_MAX__, "Moment of the picture, from the start of the storm");
    metal_environment surroundings MEANING("Turn and gain of the light past the edges of the picture");
    shading_weather_storm storm;
    effect_ground ground;
    shading_camera_view view MEANING("Camera of the picture drawn, with y up, in meters");
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it. A lens without pixels for a picture by itself");
    shading_camera_view shelter MEANING("Camera that looks along the fall, its lens sized to the picture of its depth");
    effect_ground_light light MEANING("Light the scene stands in, by which its colors are told from its shade and snow is lit");
    float level PARAMETER(parameter_unit_meter, -100000.0F, 100000.0F, "Height of the ground where no depth is given") USUAL(-10.0F, 10.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, 128, "Steps a reflection takes through the scene") USUAL(16, 48);
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_ground_weather_scene;

[[gnu::nothrow]] MEANING("Passes that wet, flood, dry, snow under or thaw a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for weather it cannot draw") size_t
effect_ground_weather_plan(const effect_ground_weather_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground_place {
    float3 point;
    float3 normal;
    float footprint;
    float sky MEANING("Share of the sky it sees") = 1.0F;
    float sun MEANING("Share of the sunlight on a face turned to the sun") = 0.0F;
    float2 reached MEANING("Shares of the rain and of the snow that arrive") = float2(1.0F);
};

struct Settled {
    float moisture MEANING("How wet its face is");
    float film MEANING("Meters of running water");
    float puddle MEANING("Meters of standing water");
    float snow MEANING("Meters of snow");
    float snowy MEANING("Share of the place that snow hides");
    float flooded MEANING("Share of it under standing water");
};

struct Ground_weather {
    effect_ground ground;

    static constexpr constant float gravity = 9.80665F;
    static constexpr constant float viscosity = 1.0e-6F;
    static constexpr constant float hour = 3.6e6F;
    static constexpr constant float lowest = -3.0F;
    static constexpr constant float rising = 2.5F;
    static constexpr constant float filling = 0.3F;

    struct Held {
        float stored MEANING("Filled share of the depth that soaks");
        float face MEANING("Filled share of its uppermost pores");
        float spots MEANING("Area drops have wet over that of the ground");
        float pooled MEANING("Mean depth of the water its hollows hold, in meters");
        float film MEANING("Meters of running water");
        float snow MEANING("Meters of water that lie as snow");
    };

    static auto received(const float3 normal, const packed_float2 slant) -> float { return metal::max(normal.y - metal::dot(float2(slant), normal.xz), 0.0F); }

    template <typename Point>
    static auto uneven(const Point point, const float pitch, const float footprint, const uint seed) -> float {
        const float seen = frequency_clamp(footprint / pitch);
        return seen > 0.0F ? seen * gradient_noise(point / pitch, seed) : 0.0F;
    }

    // --- [WATER]

    auto surface(const float pooled) const -> float { return lowest + rising * metal::powr(metal::saturate(safe_div(pooled, 0.4F * ground.soil.hollows)), filling); }

    auto pooled(const float level) const -> float { return 0.4F * ground.soil.hollows * metal::powr(metal::saturate((level - lowest) / rising), 1.0F / filling); }

    auto spotted(const Ground_place at, const float wet) const -> float {
        constexpr float pitch = 0.01F;
        constexpr float widest = 0.0063F;
        constexpr float most = 5.0F;
        constexpr uint members = 8U;
        const float3 away = metal::abs(at.normal);
        const float2 face = away.y >= metal::max(away.x, away.z) ? at.point.xz : away.x > away.z ? at.point.zy : at.point.xy;
        const float even = -expm1(-wet);
        const float seen = frequency_clamp(at.footprint / widest);
        const auto drawn = [&] {
            const int2 home = int2(metal::floor(face / pitch));
            const float dry = fold(Steps<9U * members>(), 1.0F, [&](const uint index, const float held) {
                const int2 cell = home + int2(int(index % 3U), int(index / 3U % 3U)) - 1;
                const float4 draw = unit_draws(int4(cell, int(index / 9U), 0), branch(ground.soil.seed, 3U));
                const float beyond = metal::distance(face, (float2(cell) + draw.xy) * pitch) - widest * metal::sqrt(draw.w);
                return most * draw.z < wet ? held * metal::saturate(0.5F + beyond / at.footprint) : held;
            });
            return metal::mix(even, 1.0F - dry, seen);
        };
        return seen > 0.0F && wet > 0.0F && wet < most ? drawn() : even;
    }

    // --- [PLACE]

    auto operator()(const Ground_place at, const constant effect_ground_spell* const spells, const uint count) const -> Settled {
        constexpr float water = 998.0F;
        constexpr float clinging = 5.0e-5F;
        constexpr float thinnest = 1.0e-4F;
        constexpr float skin = 0.004F;
        constexpr float level_slope = 0.002F;
        const effect_ground_soil soil = ground.soil;
        const effect_ground_snow snow = ground.snow;
        const uint drifts = branch(soil.seed, 4U);
        const auto octave = [&](const float finer, const uint index) { return uneven(at.point.xz, soil.spacing / finer, at.footprint, branch(soil.seed, index)); };
        const float height = 0.85F * octave(1.0F, 0U) + 0.45F * octave(2.7F, 1U) + 0.25F * octave(7.1F, 2U);
        const float slope = metal::sqrt(metal::max(1.0F - at.normal.y * at.normal.y, 0.0F));
        const float steep = metal::max(slope, level_slope);
        const float tilt = safe_div(slope * soil.spacing, M_PI_F * soil.hollows, INFINITY);
        const float hollow = soil.hollows * metal::exp(-tilt * tilt) * metal::saturate(at.normal.y);
        const auto standing = [&](const float level) { return hollow * metal::max(level - height, 0.0F); };
        const float ragged = snow.raggedness > 0.0F ? snow.raggedness * uneven(at.point, snow.drift / 3.0F, at.footprint, branch(drifts, 1U)) : 0.0F;
        const float holds = metal::smoothstep(metal::cos(snow.repose.y), metal::cos(snow.repose.x), at.normal.y + 0.1F * ragged);
        const float above = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * (at.point.y - snow.melt_height) / snow.feather + 0.5F * ragged);
        const float landing = holds * above * metal::max(1.0F + ragged, 0.0F) * at.reached.y;
        const float kept_light = (1.0F - metal::dot(float3(snow.color), float3(1.0F / 3.0F))) * at.sun;
        const float capacity = soil.porosity * soil.depth;

        const Held held = fold(Steps<shading_weather_most_spells>(count), Held{}, [&](const uint index, const Held before) {
            const effect_ground_spell spell = spells[index];
            const float seconds = spell.seconds;
            const float2 blowing(spell.blowing);
            const float lifted = snow.drifting * metal::length(blowing);
            const auto drifted = [&] {
                const float2 ahead = metal::normalize(blowing);
                const float ridge = uneven(float2(0.4F, 1.0F) * float2(metal::dot(at.point.xz, ahead), wedge(ahead, at.point.xz)), snow.drift, at.footprint, drifts);
                return metal::max(1.0F + lifted * (1.5F * metal::dot(at.normal.xz, ahead) + 0.5F * ridge - 0.4F * height), 0.0F);
            };
            const auto landed = [&] { return spell.snow * metal::min(received(at.normal, spell.snow_slant), 1.5F) * landing * (lifted > 0.0F ? drifted() : 1.0F); };
            const float lying = before.snow + (spell.snow > 0.0F ? landed() * seconds : 0.0F);
            const float melted = metal::min(shading_weather_thaw(spell.air, spell.sunshine * kept_light) * seconds, lying);

            const float arriving = received(at.normal, spell.rain_slant) * at.reached.x;
            const float rain = spell.rain * arriving + safe_div(melted, seconds);
            const float seepage = soil.seepage / hour;
            const float air = lying > melted ? 0.0F : spell.drying * metal::mix(0.35F, 1.0F, at.sky) * metal::clamp(1.0F + 0.4F * height, 0.4F, 1.8F);
            const float steady = rain > 0.0F ? metal::sqrt(metal::sqrt(metal::min(safe_div(rain, seepage, 1.0F), 1.0F))) : 0.0F;
            const float filled = metal::max(before.stored, metal::min(before.stored + safe_div(rain * seconds, capacity, 1.0F), steady));
            const float excess = metal::fdim(rain, seepage) * metal::smoothstep(0.85F, 1.0F, filled);
            const float soaking = safe_div(metal::fdim(steady, before.stored) * capacity, rain);
            const float running = metal::powr(3.0F * viscosity * excess * soil.run / (gravity * steep), 1.0F / 3.0F);
            const float thinned = metal::rsqrt(1.0F / metal::max(before.film * before.film, FLT_MIN) + safe_div(gravity * steep * seconds, viscosity * soil.run));

            const float level = surface(before.pooled + excess * metal::max(seconds - soaking, 0.0F));
            const float losing = metal::fdim(seepage + air, rain);
            const float bare = rain > 0.0F ? 0.0F : metal::max(seconds - safe_div(standing(level) + metal::min(before.film, clinging), losing, INFINITY), 0.0F);
            const auto drier = [&](const float share, const float room) { return bare * air > 0.0F ? metal::max(share - safe_div(bare * air, room, 1.0F), 0.0F) : share; };
            const float face = drier(metal::max(before.face, steady), soil.porosity * metal::min(soil.depth, skin));
            return Held{
                drier(filled, capacity),
                face,
                face > 0.0F ? before.spots + spell.spots * arriving * seconds + melted / clinging : 0.0F,
                pooled(level - safe_div(losing * seconds, soil.hollows)),
                excess > 0.0F ? running : metal::max(thinned - air * seconds, 0.0F),
                lying - melted
            };
        });

        const float puddle = standing(surface(held.pooled));
        const float depth = held.snow * water / snow.density;
        const float grit = metal::max(soil.roughness, thinnest);
        const float stone = depth > 0.0F ? uneven(at.point, 4.0F * grit, at.footprint, branch(drifts, 2U)) : 0.0F;
        const float over = depth / grit;
        const float covered = (1.0F - normal_survival((over - 1.0F - 0.5F * stone) / metal::mix(0.6F, 0.2F, frequency_clamp(at.footprint / (4.0F * grit))))) * metal::saturate(4.0F * over);
        return {held.face * spotted(at, held.spots), held.film, puddle, depth, covered, metal::smoothstep(0.0F, 0.3F * grit, puddle)};
    }
};

#endif
