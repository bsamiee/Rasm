#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

enum {
    effect_precipitation_classes = 3,
    effect_precipitation_most_doublings = 14,
    effect_precipitation_most_sheets = 8,
    effect_precipitation_most_lamps = 64,
    effect_precipitation_most_visits = 2048,
    effect_precipitation_widest_window = 6,
    effect_precipitation_cycle = 64
};

typedef enum __attribute__((enum_extensibility(closed))) effect_precipitation_role : uint32_t {
    effect_precipitation_role_picture MEANING("The scene with what falls between it and the eye"),
    effect_precipitation_role_scene MEANING("Light of the scene, premultiplied, which the caller gives. Without it the rain is drawn alone over nothing"),
    effect_precipitation_role_depth MEANING("Depth of the scene, coded as the view states. Without it the scene is a flat backdrop at the farthest distance"),
    effect_precipitation_role_cover MEANING("Share of the rain that shows at each place, in red, which the caller gives"),
    effect_precipitation_role_shelter MEANING("Depth seen along the fall from above, coded as the shelter view states. What lies behind it stays dry"),
    effect_precipitation_role_surroundings MEANING("Light around the scene past the edges of the picture, as metal_environment.radiance holds it"),
    effect_precipitation_role_refracted MEANING("Light a drop sends on toward the eye, by where in the picture it hangs"),
    effect_precipitation_role_diffused MEANING("Light a flake sends on toward the eye, by where in the picture it hangs"),
    effect_precipitation_role_gusts MEANING("Velocity over the mean wind, and the rainfall over its mean in alpha, across the picture and by distance")
} effect_precipitation_role;

typedef struct effect_precipitation_streak {
    float longest PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Length at which a streak is cut. The greatest leaves all that a drop falls while the shutter is open") USUAL(0.05F, 1.0F);
    float tail_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a streak where the exposure begins over that where it ends");
    float tail_opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cover where the exposure begins");
    float head_opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cover where it ends");
    float falloff PARAMETER(parameter_unit_one, 0.01F, 16.0F, "Power by which cover grows from one to the other");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which the rim fades");
} effect_precipitation_streak;

typedef struct effect_precipitation {
    shading_weather_wind wind;
    shading_weather_precipitation fall;
    effect_precipitation_streak streak;
    float count PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Drops for each one that the rainfall holds") USUAL(0.25F, 4.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Width of a drop over the one the rainfall gives it") USUAL(0.5F, 3.0F);
    float pace PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Speed of a drop over the one its width gives it") USUAL(0.25F, 1.5F);
    float sway PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Sideways swing of a flake as it falls") USUAL(0.0F, 0.05F);
    float curtains PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the rainfall from place to place, which the wind carries past as curtains") USUAL(0.0F, 0.6F);
    float ringing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the light of a drop swings as its shape rings, which beads a streak under a lamp") USUAL(0.0F, 0.6F);
    packed_float3 tint TINT("Factor on the light it sends on");
    float light PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light it sends on over what reaches it") USUAL(-1.0F, 3.0F);
    float nearest PARAMETER(parameter_unit_meter, 0.05F, 10000.0F, "Distance of the first drops") USUAL(0.5F, 5.0F);
    float farthest PARAMETER(parameter_unit_meter, 0.05F, 10000.0F, "Distance past which drops are a veil and none is drawn by itself") USUAL(20.0F, 200.0F);
    float shutter PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time the picture is exposed, over which a drop is drawn as a streak") USUAL(0.001F, 0.04F);
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the opening of the lens, which spreads drops away from the focus into discs. 0 for a pinhole") USUAL(0.0F, 0.05F);
    float focus PARAMETER(parameter_unit_meter, 0.05F, INFINITY, "Distance the lens is focused at") USUAL(1.0F, 100.0F);
    uint32_t sheets PARAMETER(parameter_unit_one, 1, effect_precipitation_most_sheets, "Sheets that hold the drops of each doubling of the distance") USUAL(2, 4);
} effect_precipitation;

typedef struct effect_precipitation_population {
    int32_t cells MEANING("Cell the eye stands in, sideways, along the fall and in depth, for the sheets across x, y and z")[3][3];
    float place MEANING("Its place in that cell, from 0 to 1")[3][3];
    packed_float3 velocity MEANING("Mean velocity past the eye, in m/s");
    packed_float2 slant MEANING("Meters crossed along x and z for each meter fallen");
    packed_float2 cell MEANING("Meters across a cell of an upright sheet, sideways and along the fall");
    float side MEANING("Meters across a cell of a level sheet");
    float start MEANING("Meters to the first of its sheets");
    float pitch MEANING("Meters from one sheet to the next");
    packed_float2 widths MEANING("Narrowest and widest drop when melted, in meters");
    float slope MEANING("Rate at which wider ones grow rare, in 1/m");
    float share MEANING("Share of cells that hold a drop");
    float stands_for MEANING("Drops each drawn one stands for");
    shading_weather_form form;
    uint32_t key;
} effect_precipitation_population;

typedef struct effect_precipitation_frame {
    metal_environment surroundings;
    shading_camera_view view;
    shading_camera_view shelter;
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along one of this one");
    effect_precipitation_streak streak;
    packed_float3 light MEANING("Factor on the light that what falls sends on");
    float width;
    float sway;
    float ringing;
    float nearest;
    float farthest;
    float shutter;
    float aperture;
    float inverse_focus;
    float carried MEANING("Seconds over which a gust has moved a drop off its course");
    float mist MEANING("Light lost to droplets along a meter");
    float veil MEANING("Light lost along a meter past the farthest drop");
    float temperature;
    float moment MEANING("Seconds into the cycle flakes tumble through");
    uint32_t sheets;
    uint32_t populations;
    uint32_t lamps;
    shading_color_encoding encoding;
    float frozen;
} effect_precipitation_frame;

typedef struct effect_precipitation_air {
    shading_camera_pose camera;
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along a cell of the gusts");
    shading_weather_wind wind;
    float time;
    float nearest;
    float curtains;
} effect_precipitation_air;

static_assert(sizeof(effect_precipitation_streak) == 24U && alignof(effect_precipitation_streak) == 4U);
static_assert(sizeof(effect_precipitation) == 140U && alignof(effect_precipitation) == 4U && __builtin_offsetof(effect_precipitation, tint) == 100U);
static_assert(sizeof(effect_precipitation_population) == 140U && alignof(effect_precipitation_population) == 4U && __builtin_offsetof(effect_precipitation_population, velocity) == 72U);
static_assert(sizeof(effect_precipitation_frame) == 496U && alignof(effect_precipitation_frame) == 8U && __builtin_offsetof(effect_precipitation_frame, corner) == 368U);
static_assert(sizeof(effect_precipitation_air) == 196U && alignof(effect_precipitation_air) == 4U);

#ifndef __METAL_VERSION__

typedef struct effect_precipitation_scene {
    double time PARAMETER(parameter_unit_second, -__DBL_MAX__, __DBL_MAX__, "Moment at the middle of the exposure. The same moment gives the same drops");
    const metal_light* _Nullable lamps MEANING("Lamps and suns that light the drops, beside what the picture shows");
    metal_environment surroundings MEANING("Turn and gain of the light past the edges of the picture");
    effect_precipitation weather;
    uint32_t lamp_count;
    packed_float3 travel PARAMETER(parameter_unit_meter_per_second, -1000.0F, 1000.0F, "Velocity of the eye. Snow streams toward a moving car");
    shading_camera_view view MEANING("Camera with y up, in meters. Its lens states the whole picture");
    packed_float4 part MEANING("First pixel and size of the piece of that picture this one holds, all 0 for the whole");
    shading_camera_view shelter MEANING("Camera that looks along the fall, for the picture of its depth");
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_precipitation_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that draw rain, sleet or snow over a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for weather it cannot draw") size_t
    effect_precipitation_plan(
        const effect_precipitation_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPTICS]

struct Water_sphere {
    static constexpr constant float index = 1.334F;

    static auto mirrored(const float cosine) -> float { return dielectric_fresnel(metal::sqrt(metal::saturate(0.5F - 0.5F * cosine)), index) * 0.25F * M_1_PI_F; }

    static auto refracted(const float cosine) -> float {
        const float bend = metal::sqrt(metal::saturate(0.5F + 0.5F * cosine));
        const float entering = index * bend - 1.0F;
        const float squared = metal::fma(index, index - 2.0F * bend, 1.0F);
        const auto passed = [&] {
            const float open = 1.0F - dielectric_fresnel(entering * metal::rsqrt(squared), index);
            return open * open * index * index * entering * (index - bend) / (4.0F * M_PI_F * bend * squared * squared);
        };
        return entering > 0.0F ? passed() : 0.0F;
    }

    static auto returned(const float cosine) -> float3 {
        constexpr float3 bow(2.4016F, 2.4094F, 2.4243F);
        constexpr float power = 0.01F;
        constexpr float softened = 0.009F;
        const float3 inside = metal::acos(metal::clamp(cosine, -1.0F, 1.0F)) - bow;
        return power * metal::smoothstep(float3(0.0F), float3(softened), inside) * metal::rsqrt(metal::max(inside, 0.25F * softened));
    }

    static auto scattered(const float cosine) -> float3 { return mirrored(cosine) + refracted(cosine) + returned(cosine); }

    static auto turned(const float3 ray, const float3 toward) -> float3 {
        const float sine = metal::min(metal::length(toward), 1.0F);
        const float inner = sine / index;
        const float2 entering(metal::sqrt(1.0F - sine * sine), sine);
        const float2 within(metal::sqrt(1.0F - inner * inner), inner);
        const float2 half_turn(metal::dot(entering, within), wedge(within, entering));
        const float2 turn(half_turn.x * half_turn.x - half_turn.y * half_turn.y, 2.0F * half_turn.x * half_turn.y);
        return turn.x * ray + turn.y * safe_normalize(toward);
    }
};

static inline auto flake_scattered(const float cosine) -> float { return 0.25F * M_1_PI_F * metal::fma(0.6F, cosine, 1.0F); }

// --- [CRYSTALS]

enum class Crystal_habit : uint { plate, needle, star };

struct Snow_crystal {
    Crystal_habit habit;
    metal::float2x2 plane;
    float2 center;
    float size;

    static auto habit_at(const float temperature, const float draw) -> Crystal_habit {
        const auto near = [&](const float peak, const float breadth) {
            const float away = (temperature - peak) / breadth;
            return metal::exp(-away * away);
        };
        const float needle = near(267.5F, 1.8F) + 0.35F * metal::smoothstep(252.0F, 246.0F, temperature);
        const float star = near(258.0F, 2.6F);
        const float plate = 0.15F + near(271.0F, 1.6F) + near(261.5F, 1.6F) + 0.3F * metal::smoothstep(254.0F, 248.0F, temperature);
        const float at = draw * (needle + star + plate);
        return at < star ? Crystal_habit::star : at < star + needle ? Crystal_habit::needle : Crystal_habit::plate;
    }

    auto cover(const float2 point, const float pixel) const -> float {
        const float2 at = plane * (point - center) / size;
        const float blur = metal::max(pixel / size, 1e-3F);
        const auto filled = [&](const float distance) { return metal::saturate(0.5F - distance / blur); };
        constexpr float2 rib(0.8660254F, 0.5F);
        const auto sector = [&] {
            const float2 half_plane = metal::abs(at);
            const float2 turned = half_plane.y > half_plane.x * 0.57735027F ? float2(metal::dot(half_plane, rib.yx), metal::abs(wedge(rib.yx, half_plane))) : half_plane;
            return turned;
        };
        switch (habit) {
        case Crystal_habit::plate: {
            const float2 folded = sector();
            const float edge = folded.x - 0.9F;
            const float ribs = metal::min(folded.y, metal::abs(folded.x - 0.55F)) - 0.02F;
            return filled(edge) * metal::mix(0.45F, 1.0F, metal::max(filled(ribs), filled(-edge - 0.05F)));
        }
        case Crystal_habit::needle:
            return filled(metal::length(float2(metal::max(metal::abs(at.x) - 0.94F, 0.0F), at.y)) - 0.06F);
        case Crystal_habit::star: {
            constexpr float spacing = 0.17F;
            const float2 folded = sector();
            const float foot = folded.x - 0.57735027F * folded.y;
            const float along = 1.1547005F * folded.y;
            const float beside = metal::abs(metal::fract(foot / spacing + 0.5F) - 0.5F) * spacing * 0.8660254F;
            const float reach = 0.52F * metal::max(1.0F - foot, 0.0F) * metal::saturate(4.0F * foot);
            const float branch = metal::max(beside - 0.02F, along - reach);
            const float stem = metal::max(folded.y - 0.035F, folded.x - 1.0F);
            const float heart = folded.x - 0.13F;
            return metal::max(filled(metal::min(stem, branch)), filled(heart));
        }
        }
    }
};

#endif
