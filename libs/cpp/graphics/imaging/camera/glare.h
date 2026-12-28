#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_glare_lobe_limit = 4, imaging_glare_tap_limit = 256 };

PRESET float imaging_glare_kept_radius = 1.69F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_glare_role : uint32_t {
    imaging_glare_role_scene MEANING("Picture whose light spreads, stored as the record says"),
    imaging_glare_role_coverage MEANING("Share of its light each place may spread, in red"),
    imaging_glare_role_distance MEANING("Meters from the lens to the scene, in red. Air then takes more from a far lamp, and a near wall receives what scatters before it"),
    imaging_glare_role_dirt MEANING("Dirt on the front of the lens, in red, over the whole picture"),
    imaging_glare_role_source MEANING("Light that spreads, linear. Alpha holds its brightness before the air where distances are given, else the share of the picture it holds back"),
    imaging_glare_role_spread MEANING("Light that arrives, linear"),
    imaging_glare_role_picture MEANING("The finished picture")
} imaging_glare_role;

typedef struct SUBJECT(light) imaging_glare_lobe {
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Red, green and blue light the lobe takes from the place it was headed for");
    float core PARAMETER(parameter_unit_one, 1.0e-9F, 1.0e+9F, "Distance over which the lobe is even, in the unit of the spread");
    float slope PARAMETER(parameter_unit_one,
        0.0F,
        64.0F,
        "Power by which light falls beyond the core. 0 is an even disc, 2 holds as much light in each doubling, 3 is haze and the eye, 4 the back of a film, and 16 and more come close to a Gaussian")
        USUAL(0.0F, 6.0F);
    float hole PARAMETER(parameter_unit_one, 0.0F, 1.0e+9F, "Distance within which the lobe holds no light");
    float reach PARAMETER(parameter_unit_one, 0.0F, 1.0e+9F, "Distance that ends the lobe, 0 for none. A slope of 2 or less has no end of its own and needs one");
} imaging_glare_lobe;

typedef struct imaging_glare_spread {
    imaging_glare_lobe lobes MEANING("Lobes, which add")[imaging_glare_lobe_limit];
    float scale SUPPLIED("Pixels of the picture for each unit of the lobes");
    uint32_t count COUNTS("lobes");
} imaging_glare_spread;

typedef struct SUBJECT(light) imaging_glare_air {
    packed_float3 extinction PARAMETER(parameter_unit_per_meter, 0.0F, 10.0F, "Red, green and blue light a meter of air scatters, 0 where nothing lies between the scene and the lens")
        USUAL(0.0F, 0.1F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance to the lamps where no picture states it") USUAL(1.0F, 1000.0F);
    float asymmetry PARAMETER(parameter_unit_one, 0.05F, 0.999F, "Mean cosine of the angle light turns by, near 1 for the droplets of a fog") USUAL(0.5F, 0.99F);
    float scale SUPPLIED("Pixels of the picture for each radian, the focal length over the pitch of a pixel");
} imaging_glare_air;

typedef struct SUBJECT(light) imaging_glare {
    imaging_glare_spread spread;
    imaging_glare_air air MEANING("What the air before the lens adds to the lobes");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a value starts to spread, 0 for all of it, as light does by itself") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around the threshold over which it eases in") USUAL(0.0F, 1.0F);
    packed_float3 tint TINT("Factor on the light that arrives, 1 to keep the light of the picture");
    float dirt PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Factor by which dirt on the front of the lens adds to the light that arrives through it") USUAL(0.0F, 4.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its brightness by which a light holds back the picture where no distance is known");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that which shows");
    uint32_t restraint MEANING("Halvings of the picture that hold back single bright texels, which would flicker as they move. Their light is then lost");
    shading_color_encoding source MEANING("How the picture is stored");
    shading_color_encoding destination MEANING("How the result is stored");

#ifdef __METAL_VERSION__
    auto light(float4 color) const -> float3;
    auto scattered(float distance) const -> float3;
    auto sent(float4 color, float share, float distance) const -> float4;
    auto joined(float4 base, float4 arriving, float3 moved, float distance, float soil) const -> float4;
    auto cause(uint index) const -> imaging_glare_lobe;
    auto causes() const -> Steps<imaging_glare_lobe_limit + 2U>;
#endif
} imaging_glare;

typedef struct imaging_glare_level {
    float texel MEANING("Pixels of the picture across a texel of the finer of two levels, 1 for the picture itself");
    uint32_t widest MEANING("1 where no wider level follows, which takes the light beyond it too");
} imaging_glare_level;

static_assert(sizeof(imaging_glare_lobe) == 28U && alignof(imaging_glare_lobe) == 4U);
static_assert(sizeof(imaging_glare_spread) == 120U && alignof(imaging_glare_spread) == 4U);
static_assert(sizeof(imaging_glare_air) == 24U && alignof(imaging_glare_air) == 4U);
static_assert(sizeof(imaging_glare) == 188U && alignof(imaging_glare) == 4U);
static_assert(sizeof(imaging_glare_level) == 8U && alignof(imaging_glare_level) == 4U);
static_assert(__builtin_offsetof(imaging_glare_spread, scale) == 112U && __builtin_offsetof(imaging_glare, air) == 120U && __builtin_offsetof(imaging_glare, threshold) == 144U);
static_assert(__builtin_offsetof(imaging_glare, tint) == 152U && __builtin_offsetof(imaging_glare, source) == 180U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAW]

static inline float imaging_glare_light(const float slope, const float ratio) {
    const float power = 0.5F * slope - 1.0F;
    const float extent = __builtin_logf(1.0F + ratio * ratio);
    const float turn = power * extent;
    return __builtin_fabsf(turn) < 1.0e-3F ? extent * (1.0F - 0.5F * turn) : (1.0F - __builtin_expf(-turn)) / power;
}

static inline float imaging_glare_whole(const imaging_glare_lobe lobe) { return lobe.reach > 0.0F ? imaging_glare_light(lobe.slope, lobe.reach / lobe.core) : 1.0F / (0.5F * lobe.slope - 1.0F); }

static inline float imaging_glare_enclosed(const imaging_glare_lobe lobe, const float distance) {
    const float hole = imaging_glare_light(lobe.slope, lobe.hole / lobe.core);
    const float share = (imaging_glare_light(lobe.slope, distance / lobe.core) - hole) / (imaging_glare_whole(lobe) - hole);
    return share < 0.0F ? 0.0F : share < 1.0F ? share : 1.0F;
}

static inline float imaging_glare_distance(const imaging_glare_lobe lobe, const float share) {
    const float hole = imaging_glare_light(lobe.slope, lobe.hole / lobe.core);
    const float light = hole + share * (imaging_glare_whole(lobe) - hole);
    const float power = 0.5F * lobe.slope - 1.0F;
    const float turn = power * light;
    const float extent = __builtin_fabsf(turn) < 1.0e-3F ? light * (1.0F + 0.5F * turn) : -__builtin_logf(1.0F - turn) / power;
    return lobe.core * __builtin_sqrtf(__builtin_expf(extent) - 1.0F);
}

// --- [CAUSES]

#ifndef __METAL_VERSION__
static inline imaging_glare_spread imaging_glare_in_eye(const float years, const float scale) {
    const float veil = 0.138F * (1.0F + __builtin_powf(years / 70.0F, 4.0F));
    const imaging_glare_spread spread = {{{{0.478F, 0.478F, 0.478F}, 6.98132e-4F, 3.0F, 0.0F, 0.0F}, {{veil, veil, veil}, 9.48871e-4F, 2.0F, 0.0F, 1.57079633F}}, scale, 2U};
    return spread;
}

static inline imaging_glare_spread imaging_glare_behind_film(const packed_float3 share, const float base, const float index, const float scale) {
    const imaging_glare_spread spread = {{{share, 2.0F * base, 4.0F, 2.0F * base / __builtin_sqrtf(index * index - 1.0F), 0.0F}}, scale, 1U};
    return spread;
}

static inline imaging_glare_spread imaging_glare_by_color(const packed_float3 share, const packed_float3 core, const packed_float3 reach, const float slope, const float scale) {
    const imaging_glare_spread even = {{{share, core.x, slope, 0.0F, reach.x}}, scale, 1U};
    const imaging_glare_spread colored = {
        {{{share.x, 0.0F, 0.0F}, core.x, slope, 0.0F, reach.x}, {{0.0F, share.y, 0.0F}, core.y, slope, 0.0F, reach.y}, {{0.0F, 0.0F, share.z}, core.z, slope, 0.0F, reach.z}}, scale, 3U
    };
    const float across = core.x + reach.x;
    const float along = core.y + reach.y;
    const float beyond = core.z + reach.z;
    return across <= along && along <= beyond && beyond <= across ? even : colored;
}

static inline imaging_glare_spread imaging_glare_halo(const packed_float3 share, const packed_float3 reach, const float core, const float falloff, const float scale) {
    const packed_float3 cores = {core, core, core};
    return imaging_glare_by_color(share, cores, reach, 2.0F + falloff, scale);
}

static inline imaging_glare_spread imaging_glare_soft_halo(const packed_float3 share, const packed_float3 deviation, const float scale) {
    const packed_float3 cores = {8.0F * deviation.x, 8.0F * deviation.y, 8.0F * deviation.z};
    const packed_float3 endless = {0.0F, 0.0F, 0.0F};
    return imaging_glare_by_color(share, cores, endless, 64.0F, scale);
}

// --- [PLAN]

[[gnu::nothrow]] size_t imaging_glare_plan(
    const imaging_glare* _Nonnull glare, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [SELECTION]

inline auto imaging_glare::light(const float4 color) const -> float3 {
    const float coverage = association(color.a);
    return bright_light(color.rgb, threshold * coverage, knee * coverage);
}

// --- [SPREADING]

static inline auto lane_share(const float3 shares) -> float4 { return float4(shares, luminance(shares)); }

inline auto imaging_glare::scattered(const float distance) const -> float3 {
    const float3 extinction(air.extinction);
    const float reached = is_surface(distance) ? distance : depth_background_limit;
    return metal::any(extinction > 0.0F) ? safe_div(-expm1(-extinction * reached), -expm1(-extinction * air.distance)) : float3(1.0F);
}

inline auto imaging_glare::sent(const float4 color, const float share, const float distance) const -> float4 {
    const float3 own = share > 0.0F ? metal::min(share * light(color), float(HALF_MAX)) : float3(0.0F);
    return distance >= 0.0F ? float4(own * scattered(distance), luminance(own)) : float4(own, opacity * metal::saturate(metal::max3(own.r, own.g, own.b)));
}

inline auto imaging_glare::causes() const -> Steps<imaging_glare_lobe_limit + 2U> {
    return Steps<imaging_glare_lobe_limit + 2U>(metal::min(spread.count, uint(imaging_glare_lobe_limit)) + (metal::any(float3(air.extinction) > 0.0F) ? 2U : 0U));
}

inline auto imaging_glare::cause(const uint index) const -> imaging_glare_lobe {
    const uint count = metal::min(spread.count, uint(imaging_glare_lobe_limit));
    const auto turned = [&] {
        const float3 depth = float3(air.extinction) * air.distance;
        const float3 once = depth * metal::exp(-depth);
        const float3 more = metal::max(-expm1(-depth) - once, 0.0F);
        const float times = depth.g > 0.05F ? (depth.g - once.g) / more.g : 2.0F + depth.g / 3.0F;
        const float asymmetry = index > count ? metal::powr(air.asymmetry, times) : air.asymmetry;
        return imaging_glare_lobe{index > count ? more : once, 0.5F * air.scale * (1.0F - asymmetry) * metal::rsqrt(asymmetry), 3.0F, 0.0F, 0.0F};
    };
    const auto stated = [&] {
        const imaging_glare_lobe lobe = spread.lobes[index];
        return imaging_glare_lobe{lobe.share, spread.scale * lobe.core, lobe.slope, spread.scale * lobe.hole, spread.scale * lobe.reach};
    };
    return index < count ? stated() : turned();
}

static inline auto imaging_glare_moved(const thread imaging_glare& glare, const float texel, const bool widest) -> float3 {
    return fold(glare.causes(), float3(0.0F), [&](const uint index, const float3 held) {
        const imaging_glare_lobe lobe = glare.cause(index);
        const float near = 0.5F * imaging_glare_kept_radius * texel;
        return held + float3(lobe.share) * ((widest ? 1.0F : imaging_glare_enclosed(lobe, 2.0F * near)) - imaging_glare_enclosed(lobe, near));
    });
}

static inline auto imaging_glare_taken(const thread imaging_glare& glare) -> float3 { return imaging_glare_moved(glare, 2.0F, true); }

template <typename Tap>
[[gnu::always_inline]] static inline auto imaging_glare_gathered(const thread imaging_glare& glare, const float taps, const float turn, const Tap tap) -> float4 {
    const auto causes = glare.causes();
    const Steps<imaging_glare_tap_limit> places(metal::max(taps / float(metal::max(causes.count, 1U)), 1.0F));
    return fold(causes, float4(0.0F), [&](const uint index, const float4 held) {
        const imaging_glare_lobe lobe = glare.cause(index);
        return held + lane_share(float3(lobe.share)) / float(places.count) * fold(places, float4(0.0F), [&](const uint place, const float4 sum) {
            const Sample_point point = fibonacci_point(place, places.count, float2(turn / math_tau, 0.5F));
            return sum + tap(point.around(imaging_glare_distance(lobe, point.scalar())));
        });
    });
}

// --- [JOINING]

inline auto imaging_glare::joined(const float4 base, const float4 arriving, const float3 moved, const float distance, const float soil) const -> float4 {
    const bool placed = distance >= 0.0F;
    const auto before = [&] { return metal::saturate(safe_div(luminance(scattered(distance)) * arriving.a, luminance(arriving.rgb), 1.0F)); };
    const float3 gained = (placed ? before() : 1.0F) * (1.0F + dirt * soil) * arriving.rgb;
    return float4(base.rgb * (placed ? 1.0F : metal::saturate(1.0F - arriving.a * occlusion)) + float3(tint) * gained - moved, base.a);
}
#endif
