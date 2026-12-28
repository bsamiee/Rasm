#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { glare_lobe_limit = 4, glare_tap_limit = 256 };

PRESET float glare_kept_radius = 1.69F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum glare_role : uint32_t {
    glare_role_scene MEANING("Picture whose light spreads, stored as the record says"),
    glare_role_coverage MEANING("Share of its light each place may spread, in red"),
    glare_role_distance MEANING("Meters from the lens to the scene, in red. Air then takes more from a far lamp, and a near wall receives what scatters before it"),
    glare_role_dirt MEANING("Dirt on the front of the lens, in red, over the whole picture"),
    glare_role_source MEANING("Light that spreads, linear. Alpha holds its brightness before the air where distances are given, else the share of the picture it holds back"),
    glare_role_spread MEANING("Light that arrives, linear"),
    glare_role_picture MEANING("The finished picture")
} glare_role;

typedef struct Glare_lobe {
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Red, green and blue light the lobe takes from the place it was headed for");
    float core MEANING("Distance over which the lobe is even, in the unit of the spread");
    float slope PARAMETER(parameter_unit_one,
        0.0F,
        64.0F,
        "Power by which light falls beyond the core. 0 is an even disc, 2 holds as much light in each doubling, 3 is haze and the eye, 4 the back of a film, and 16 and more come close to a Gaussian")
        USUAL(0.0F, 6.0F);
    float hole MEANING("Distance within which the lobe holds no light");
    float reach MEANING("Distance that ends the lobe, 0 for none. A slope of 2 or less has no end of its own and needs one");
} Glare_lobe;

typedef struct Glare_spread {
    Glare_lobe lobes[glare_lobe_limit];
    float scale MEANING("Pixels of the picture for each unit of the lobes");
    uint32_t count;
} Glare_spread;

typedef struct Glare_air {
    packed_float3 extinction PARAMETER(parameter_unit_per_meter, 0.0F, 10.0F, "Red, green and blue light a meter of air scatters, 0 where nothing lies between the scene and the lens")
        USUAL(0.0F, 0.1F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance to the lamps where no picture states it") USUAL(1.0F, 1000.0F);
    float asymmetry PARAMETER(parameter_unit_one, 0.05F, 0.999F, "Mean cosine of the angle light turns by, near 1 for the droplets of a fog") USUAL(0.5F, 0.99F);
    float scale MEANING("Pixels of the picture for each radian, the focal length over the pitch of a pixel");
} Glare_air;

#ifdef __METAL_VERSION__
struct Glare_cause {
    Glare_lobe lobe;
    float scale;
};
#endif

typedef struct Glare {
    Glare_spread spread;
    Glare_air air MEANING("What the air before the lens adds to the lobes");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a value starts to spread, 0 for all of it, as light does by itself") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around the threshold over which it eases in") USUAL(0.0F, 1.0F);
    packed_float3 tint TINT("Factor on the light that arrives, 1 to keep the light of the picture");
    float dirt PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Factor by which dirt on the front of the lens adds to the light that arrives through it") USUAL(0.0F, 4.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its brightness by which a light holds back the picture where no distance is known");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that which shows");
    uint32_t restraint MEANING("Halvings of the picture that hold back single bright texels, which would flicker as they move. Their light is then lost");
    metal_display_encoding source MEANING("How the picture is stored");
    metal_display_encoding destination MEANING("How the result is stored");

#ifdef __METAL_VERSION__
    auto light(float4 color) const -> float3;
    auto scattered(float distance) const -> float3;
    auto cause(uint index) const -> Glare_cause;
    auto causes() const -> Steps<glare_lobe_limit + 2U>;
#endif
} Glare;

typedef struct Glare_level {
    float texel MEANING("Pixels of the picture across a texel of the finer of two levels, 1 for the picture itself");
    uint32_t widest MEANING("1 where no wider level follows, which takes the light beyond it too");
} Glare_level;

static_assert(sizeof(Glare_lobe) == 28U && alignof(Glare_lobe) == 4U);
static_assert(sizeof(Glare_spread) == 120U && alignof(Glare_spread) == 4U);
static_assert(sizeof(Glare_air) == 24U && alignof(Glare_air) == 4U);
static_assert(sizeof(Glare) == 188U && alignof(Glare) == 4U);
static_assert(sizeof(Glare_level) == 8U && alignof(Glare_level) == 4U);
static_assert(__builtin_offsetof(Glare_spread, scale) == 112U && __builtin_offsetof(Glare, air) == 120U && __builtin_offsetof(Glare, threshold) == 144U);
static_assert(__builtin_offsetof(Glare, tint) == 152U && __builtin_offsetof(Glare, source) == 180U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAW]

static inline float glare_light(const float slope, const float ratio) {
    const float power = 0.5F * slope - 1.0F;
    const float extent = __builtin_logf(1.0F + ratio * ratio);
    const float turn = power * extent;
    return __builtin_fabsf(turn) < 1.0e-3F ? extent * (1.0F - 0.5F * turn) : (1.0F - __builtin_expf(-turn)) / power;
}

static inline float glare_whole(const Glare_lobe lobe) { return lobe.reach > 0.0F ? glare_light(lobe.slope, lobe.reach / lobe.core) : 1.0F / (0.5F * lobe.slope - 1.0F); }

static inline float glare_enclosed(const Glare_lobe lobe, const float distance) {
    const float hole = glare_light(lobe.slope, lobe.hole / lobe.core);
    const float share = (glare_light(lobe.slope, distance / lobe.core) - hole) / (glare_whole(lobe) - hole);
    return share < 0.0F ? 0.0F : share < 1.0F ? share : 1.0F;
}

static inline float glare_distance(const Glare_lobe lobe, const float share) {
    const float hole = glare_light(lobe.slope, lobe.hole / lobe.core);
    const float light = hole + share * (glare_whole(lobe) - hole);
    const float power = 0.5F * lobe.slope - 1.0F;
    const float turn = power * light;
    const float extent = __builtin_fabsf(turn) < 1.0e-3F ? light * (1.0F + 0.5F * turn) : -__builtin_logf(1.0F - turn) / power;
    return lobe.core * __builtin_sqrtf(__builtin_expf(extent) - 1.0F);
}

// --- [CAUSES]

#ifndef __METAL_VERSION__
static inline Glare_spread glare_in_eye(const float years, const float scale) {
    const float aged = 1.0F + __builtin_powf(years / 70.0F, 4.0F);
    const float veil = 0.138F * aged;
    const Glare_lobe none = {{0.0F, 0.0F, 0.0F}, 1.0F, 3.0F, 0.0F, 0.0F};
    const Glare_spread spread = {{{{0.478F, 0.478F, 0.478F}, 6.98132e-4F, 3.0F, 0.0F, 0.0F}, {{veil, veil, veil}, 9.48871e-4F, 2.0F, 0.0F, 1.57079633F}, none, none}, scale, 2U};
    return spread;
}

static inline Glare_spread glare_behind_film(const packed_float3 share, const float base, const float index, const float scale) {
    const Glare_lobe none = {{0.0F, 0.0F, 0.0F}, 1.0F, 3.0F, 0.0F, 0.0F};
    const Glare_spread spread = {{{share, 2.0F * base, 4.0F, 2.0F * base / __builtin_sqrtf(index * index - 1.0F), 0.0F}, none, none, none}, scale, 1U};
    return spread;
}

static inline Glare_spread glare_halo(const packed_float3 share, const packed_float3 reach, const float core, const float falloff, const float scale) {
    const float slope = 2.0F + falloff;
    const Glare_lobe none = {{0.0F, 0.0F, 0.0F}, 1.0F, 3.0F, 0.0F, 0.0F};
    const Glare_spread even = {{{share, core, slope, 0.0F, reach.x}, none, none, none}, scale, 1U};
    const Glare_spread colored = {
        {{{share.x, 0.0F, 0.0F}, core, slope, 0.0F, reach.x}, {{0.0F, share.y, 0.0F}, core, slope, 0.0F, reach.y}, {{0.0F, 0.0F, share.z}, core, slope, 0.0F, reach.z}, none}, scale, 3U
    };
    return reach.x == reach.y && reach.y == reach.z ? even : colored;
}

static inline Glare_spread glare_soft_halo(const packed_float3 share, const packed_float3 deviation, const float scale) {
    const float slope = 64.0F;
    const float width = __builtin_sqrtf(slope);
    const Glare_lobe none = {{0.0F, 0.0F, 0.0F}, 1.0F, 3.0F, 0.0F, 0.0F};
    const Glare_spread even = {{{share, width * deviation.x, slope, 0.0F, 0.0F}, none, none, none}, scale, 1U};
    const Glare_spread colored = {
        {{{share.x, 0.0F, 0.0F}, width * deviation.x, slope, 0.0F, 0.0F},
            {{0.0F, share.y, 0.0F}, width * deviation.y, slope, 0.0F, 0.0F},
            {{0.0F, 0.0F, share.z}, width * deviation.z, slope, 0.0F, 0.0F},
            none},
        scale,
        3U
    };
    return deviation.x == deviation.y && deviation.y == deviation.z ? even : colored;
}

// --- [PLAN]

size_t imaging_glare_plan(const Glare* _Nonnull glare, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [SELECTION]

inline auto Glare::light(const float4 color) const -> float3 {
    const float coverage = translucency(color.a);
    return bright_light(color.rgb, threshold * coverage, knee * coverage);
}

// --- [SPREADING]

inline auto Glare::scattered(const float distance) const -> float3 {
    const float3 extinction(air.extinction);
    return metal::any(extinction > 0.0F) ? safe_div(shading::removed_share(extinction * distance), shading::removed_share(extinction * air.distance)) : float3(1.0F);
}

inline auto Glare::causes() const -> Steps<glare_lobe_limit + 2U> {
    return Steps<glare_lobe_limit + 2U>(metal::min(spread.count, uint(glare_lobe_limit)) + (metal::any(float3(air.extinction) > 0.0F) ? 2U : 0U));
}

inline auto Glare::cause(const uint index) const -> Glare_cause {
    const auto turned = [&](const bool again) {
        const float3 depth = float3(air.extinction) * air.distance;
        const float3 once = depth * metal::exp(-depth);
        const float3 more = metal::max(shading::removed_share(depth) - once, 0.0F);
        const float times = depth.g > 0.05F ? (depth.g - once.g) / more.g : 2.0F + depth.g / 3.0F;
        const float asymmetry = again ? metal::powr(air.asymmetry, times) : air.asymmetry;
        return Glare_cause{{again ? more : once, 0.5F * (1.0F - asymmetry) * metal::rsqrt(asymmetry), 3.0F, 0.0F, 0.0F}, air.scale};
    };
    const uint stated = metal::min(spread.count, uint(glare_lobe_limit));
    return index < stated ? Glare_cause{spread.lobes[index], spread.scale} : turned(index > stated);
}

static inline auto glare_moved(const thread Glare& glare, const float texel, const bool widest) -> float3 {
    return fold(glare.causes(), float3(0.0F), [&](const uint index, const float3 held) {
        const Glare_cause cause = glare.cause(index);
        const float near = 0.5F * glare_kept_radius * texel / cause.scale;
        return held + float3(cause.lobe.share) * ((widest ? 1.0F : glare_enclosed(cause.lobe, 2.0F * near)) - glare_enclosed(cause.lobe, near));
    });
}

static inline auto glare_taken(const thread Glare& glare) -> float3 { return glare_moved(glare, 2.0F, true); }

template <typename Tap>
[[gnu::always_inline]] static inline auto glare_gathered(const thread Glare& glare, const float taps, const float turn, const Tap tap) -> float3 {
    const auto causes = glare.causes();
    const Steps<glare_tap_limit> places(metal::max(taps / float(metal::max(causes.count, 1U)), 1.0F));
    return fold(causes, float3(0.0F), [&](const uint index, const float3 held) {
        const Glare_cause cause = glare.cause(index);
        const float3 light = fold(places, float3(0.0F), [&](const uint place, const float3 sum) {
            const float distance = cause.scale * glare_distance(cause.lobe, (float(place) + 0.5F) / float(places.count));
            return sum + tap(distance * bearing(turn + math_golden_angle * float(place)));
        });
        return held + float3(cause.lobe.share) * light / float(places.count);
    });
}

// --- [JOINING]

static inline auto glare_joined(const thread Glare& glare, const float4 base, const float3 arriving, const float3 moved, const float held_back) -> float4 {
    return float4(base.rgb * metal::saturate(1.0F - held_back * glare.occlusion) + float3(glare.tint) * arriving - moved, base.a);
}
#endif
