#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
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

enum { imaging_glare_lobe_limit = 8, imaging_glare_cause_limit = 8, imaging_glare_tap_limit = 256, imaging_glare_halving_limit = 12, imaging_glare_far_overlap = 2 };

PRESET float imaging_glare_kept_radius = 1.69F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_glare_role : uint32_t {
    imaging_glare_role_scene MEANING("Picture whose light spreads, stored as the record says"),
    imaging_glare_role_coverage MEANING("Share of its light each place may spread, in red"),
    imaging_glare_role_distance MEANING("Meters along the view to what each place shows, in red. Air then takes more from a far lamp, and a near wall receives what scatters before it"),
    imaging_glare_role_dirt MEANING("Dirt on the front of the lens, in red, over all that is drawn"),
    imaging_glare_role_source MEANING("Light that spreads, linear. Alpha holds its brightness before the air where distances are given, else the share of the picture it holds back"),
    imaging_glare_role_spread MEANING("Light that arrives, linear"),
    imaging_glare_role_picture MEANING("The finished picture"),
    imaging_glare_role_far MEANING("Light that arrives from afar, linear, gathered once over a halved copy of the whole picture. A part of the picture then adds only what is near to it")
} imaging_glare_role;

typedef struct SUBJECT(light) imaging_glare_lobe {
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Red, green and blue light the lobe takes from the place it was headed for");
    float core PARAMETER(parameter_unit_short_side, 1.0e-9F, 1.0e+9F, "Distance over which the lobe is even") USUAL(1.0e-4F, 0.1F);
    float slope PARAMETER(parameter_unit_one,
        0.0F,
        64.0F,
        "Power by which light falls beyond the core. 0 is an even disc, 2 holds as much light in each doubling, 3 is haze and the eye, 4 the back of a film, and 16 and more come close to a Gaussian")
        USUAL(0.0F, 6.0F);
    float hole PARAMETER(parameter_unit_short_side, 0.0F, 1.0e+9F, "Distance within which the lobe holds no light") USUAL(0.0F, 0.1F);
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 1.0e+9F, "Distance that ends the lobe, 0 for none. A slope of 2 or less has no end of its own and needs one") USUAL(0.0F, 1.0F);
} imaging_glare_lobe;

typedef struct imaging_glare_spread {
    imaging_glare_lobe lobes MEANING("Lobes, which add, their distances in pixels of the picture")[imaging_glare_lobe_limit];
    uint32_t count COUNTS("lobes");
} imaging_glare_spread;

// --- [CAUSES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_glare_kind : uint32_t {
    imaging_glare_kind_halo MEANING("Light that loses even stops with each doubling of the distance, as behind a diffusion filter"),
    imaging_glare_kind_soft MEANING("Light close to a Gaussian, which ends softly"),
    imaging_glare_kind_film MEANING("Light the back of a film returns, a ring around a lamp"),
    imaging_glare_kind_eye MEANING("Light the eye of the viewer scatters"),
    imaging_glare_kind_lobe MEANING("One lobe, as it was measured")
} imaging_glare_kind;

typedef struct SUBJECT(light) imaging_glare_halo {
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Red, green and blue light it takes from the place it was headed for") USUAL(0.0F, 0.5F);
    packed_float3 reach PARAMETER(parameter_unit_short_side, 0.0F, 1.0e+3F, "Distance at which its red, green and blue light end") USUAL(0.0F, 1.0F);
    float core PARAMETER(parameter_unit_short_side, 1.0e-9F, 1.0e+3F, "Distance over which it is even") USUAL(1.0e-4F, 0.01F);
    float falloff PARAMETER(parameter_unit_one, -2.0F, 62.0F, "Stops lost with each doubling of the distance, over all the light a ring holds") USUAL(0.0F, 4.0F);
} imaging_glare_halo;

typedef struct SUBJECT(light) imaging_glare_soft {
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Red, green and blue light it takes from the place it was headed for") USUAL(0.0F, 0.5F);
    packed_float3 deviation PARAMETER(parameter_unit_short_side, 1.0e-9F, 1.0e+3F, "Standard deviation of its red, green and blue light") USUAL(1.0e-4F, 0.1F);
} imaging_glare_soft;

typedef struct SUBJECT(light) imaging_glare_film {
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Red, green and blue light the back returns. A backing against halation leaves almost none") USUAL(0.0F, 0.2F);
    float thickness PARAMETER(parameter_unit_meter, 1.0e-9F, 0.01F, "Thickness of the base") USUAL(1.0e-4F, 2.0e-4F);
    float index PARAMETER(parameter_unit_one, 1.01F, 2.5F, "Refractive index of the base, which sets where the ring starts") USUAL(1.48F, 1.65F);
    float side PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Shorter side of the picture on the film") USUAL(0.005F, 0.1F);
} imaging_glare_film;

typedef struct SUBJECT(light) imaging_glare_eye {
    float years PARAMETER(parameter_unit_one, 0.0F, 120.0F, "Age of the viewer in years, as an older eye scatters more") USUAL(20.0F, 80.0F);
} imaging_glare_eye;

typedef struct __attribute__((swift_attr("BitwiseCopyable"))) SUBJECT(light) imaging_glare_cause {
    imaging_glare_kind kind MEANING("What spreads the light");

    union {
        imaging_glare_halo halo;
        imaging_glare_soft soft;
        imaging_glare_film film;
        imaging_glare_eye eye;
        imaging_glare_lobe lobe;
    };
} imaging_glare_cause;

// --- [GLARE]

typedef struct SUBJECT(light) imaging_glare_air {
    packed_float3 extinction LANES("red", "green", "blue")
        PARAMETER(parameter_unit_per_meter, 0.0F, 10.0F, "Red, green and blue light a meter of air scatters, 0 where nothing lies between the scene and the lens") USUAL(0.0F, 0.1F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance to the lamps where no picture states it") USUAL(1.0F, 1000.0F);
    float asymmetry PARAMETER(parameter_unit_one, 0.05F, 0.999F, "Mean cosine of the angle light turns by, near 1 for the droplets of a fog") USUAL(0.5F, 0.99F);
} imaging_glare_air;

typedef struct SUBJECT(light) imaging_glare {
    imaging_glare_spread spread SUPPLIED("Lobes of its causes, which the plan works out for the picture it draws");
    imaging_glare_air air MEANING("What the air before the lens adds to the causes");
    float radian SUPPLIED("Pixels of the picture for each radian in its middle, the focal length over the pitch of a pixel, which the air and the eye read");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a value starts to spread, 0 for all of it, as light does by itself") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around the threshold over which it eases in") USUAL(0.0F, 1.0F);
    packed_float3 tint TINT("Factor on the light that arrives, 1 to keep the light of the picture");
    float dirt PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Factor by which dirt on the front of the lens adds to the light that arrives through it") USUAL(0.0F, 4.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its brightness by which a light holds back the picture where no distance is known");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that which shows");
    uint32_t restraint PARAMETER(parameter_unit_one, 0, 16, "Halvings of the picture that hold back single bright texels, which would flicker as they move. Their light is then lost") USUAL(0, 3);
    float highlights PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Stops by which clipped white was brighter than the picture holds") USUAL(0.0F, 4.0F);
    shading_color_encoding stored SUPPLIED("How the picture is stored");
    shading_color_encoding destination SUPPLIED("How the result is stored");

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
    uint32_t joins MEANING("1 where the light of the finer level is added");
    packed_float2 origin MEANING("Texel of the finer level under the first one drawn, in the picture the wider one is of");
    packed_float2 whole MEANING("Texels of the finer level across that picture");
} imaging_glare_level;

static_assert(sizeof(imaging_glare_lobe) == 28U && alignof(imaging_glare_lobe) == 4U);
static_assert(sizeof(imaging_glare_spread) == 228U && alignof(imaging_glare_spread) == 4U);
static_assert(sizeof(imaging_glare_halo) == 32U && sizeof(imaging_glare_soft) == 24U && sizeof(imaging_glare_film) == 24U && sizeof(imaging_glare_eye) == 4U);
static_assert(sizeof(imaging_glare_cause) == 36U && alignof(imaging_glare_cause) == 4U && __builtin_offsetof(imaging_glare_cause, halo) == 4U);
static_assert(sizeof(imaging_glare_air) == 20U && alignof(imaging_glare_air) == 4U);
static_assert(sizeof(imaging_glare) == 300U && alignof(imaging_glare) == 4U);
static_assert(sizeof(imaging_glare_level) == 28U && alignof(imaging_glare_level) == 4U);
static_assert(__builtin_offsetof(imaging_glare_spread, count) == 224U && __builtin_offsetof(imaging_glare, air) == 228U && __builtin_offsetof(imaging_glare, threshold) == 252U);
static_assert(__builtin_offsetof(imaging_glare, tint) == 260U && __builtin_offsetof(imaging_glare, highlights) == 288U && __builtin_offsetof(imaging_glare, stored) == 292U);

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
static inline imaging_glare_spread imaging_glare_by_color(const packed_float3 share, const packed_float3 core, const packed_float3 reach, const float slope, const float scale) {
    const imaging_glare_spread even = {{{share, scale * core.x, slope, 0.0F, scale * reach.x}}, 1U};
    const imaging_glare_spread colored = {
        {{{share.x, 0.0F, 0.0F}, scale * core.x, slope, 0.0F, scale * reach.x},
            {{0.0F, share.y, 0.0F}, scale * core.y, slope, 0.0F, scale * reach.y},
            {{0.0F, 0.0F, share.z}, scale * core.z, slope, 0.0F, scale * reach.z}},
        3U
    };
    const float across = core.x + reach.x;
    const float along = core.y + reach.y;
    const float beyond = core.z + reach.z;
    return across <= along && along <= beyond && beyond <= across ? even : colored;
}

MEANING("Lobes of one cause in pixels, for a picture whose shorter side holds so many, and whose middle holds so many for each radian") static inline imaging_glare_spread imaging_glare_caused(
    const imaging_glare_cause cause, const float side, const float radian) {
    switch (cause.kind) {
    case imaging_glare_kind_halo: {
        const packed_float3 cores = {cause.halo.core, cause.halo.core, cause.halo.core};
        return imaging_glare_by_color(cause.halo.share, cores, cause.halo.reach, 2.0F + cause.halo.falloff, side);
    }
    case imaging_glare_kind_soft: {
        const packed_float3 cores = {8.0F * cause.soft.deviation.x, 8.0F * cause.soft.deviation.y, 8.0F * cause.soft.deviation.z};
        const packed_float3 endless = {0.0F, 0.0F, 0.0F};
        return imaging_glare_by_color(cause.soft.share, cores, endless, 64.0F, side);
    }
    case imaging_glare_kind_film: {
        const float across = 2.0F * cause.film.thickness * side / cause.film.side;
        const imaging_glare_spread spread = {{{cause.film.share, across, 4.0F, across / __builtin_sqrtf(cause.film.index * cause.film.index - 1.0F), 0.0F}}, 1U};
        return spread;
    }
    case imaging_glare_kind_eye: {
        const float veil = 0.138F * (1.0F + __builtin_powf(cause.eye.years / 70.0F, 4.0F));
        const imaging_glare_spread spread = {{{{0.478F, 0.478F, 0.478F}, 6.98132e-4F * radian, 3.0F, 0.0F, 0.0F}, {{veil, veil, veil}, 9.48871e-4F * radian, 2.0F, 0.0F, 1.57079633F * radian}}, 2U};
        return spread;
    }
    case imaging_glare_kind_lobe:
        break;
    }
    const imaging_glare_spread stated = {{{cause.lobe.share, side * cause.lobe.core, cause.lobe.slope, side * cause.lobe.hole, side * cause.lobe.reach}}, 1U};
    return stated;
}

static inline packed_float3 imaging_glare_share(const imaging_glare_spread spread) {
    packed_float3 share = {0.0F, 0.0F, 0.0F};
    for (uint32_t index = 0U; index < spread.count; ++index) {
        share.x += spread.lobes[index].share.x;
        share.y += spread.lobes[index].share.y;
        share.z += spread.lobes[index].share.z;
    }
    return share;
}

MEANING("Lobes of both, up to the most one spread holds. What is added takes its share of the light the others send on, so together they take no more than all of it") static inline imaging_glare_spread
    imaging_glare_with(imaging_glare_spread held, const imaging_glare_spread added) {
    const packed_float3 taken = imaging_glare_share(held);
    const packed_float3 asked = imaging_glare_share(added);
    const packed_float3 part = {
        (1.0F - taken.x) / (asked.x > 1.0F ? asked.x : 1.0F), (1.0F - taken.y) / (asked.y > 1.0F ? asked.y : 1.0F), (1.0F - taken.z) / (asked.z > 1.0F ? asked.z : 1.0F)};
    for (uint32_t index = 0U; index < added.count && held.count < imaging_glare_lobe_limit; ++index) {
        imaging_glare_lobe lobe = added.lobes[index];
        lobe.share.x *= part.x;
        lobe.share.y *= part.y;
        lobe.share.z *= part.z;
        held.lobes[held.count] = lobe;
        held.count += 1U;
    }
    return held;
}

// --- [PLAN]

#pragma clang assume_nonnull begin

ROWS(imaging_glare_cause);

typedef struct SUBJECT(light) imaging_glare_scene {
    imaging_glare_cause_rows causes MEANING("What spreads the light behind the air, each cause by a law of its own. Each takes its share of the light the ones before it send on");
    imaging_glare glare;
    float strength PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on the light the causes and the air take from its place, up to all of it") USUAL(0.0F, 4.0F);
    float size PARAMETER(parameter_unit_one, 1.0e-3F, 1000.0F, "Factor on the distances the causes spread it over") USUAL(0.25F, 4.0F);
    uint32_t halvings SUPPLIED("Times the whole picture was halved to the copy its far light is gathered over");
    metal_grid_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it");
    metal_grid_origin whole SUPPLIED("Pixels of the whole picture, by which every distance counts. 0 where the picture is all of it");
} imaging_glare_scene;

[[gnu::nothrow]] MEANING("Passes that spread the light of a picture as its causes and the air scatter it") size_t imaging_glare_plan(
    const imaging_glare_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [SELECTION]

inline auto imaging_glare::light(const float4 color) const -> float3 {
    const float coverage = association(color.a);
    return bright_light(highlights_raised(color, highlights).rgb, threshold * coverage, knee * coverage);
}

// --- [SPREADING]

static inline auto lane_share(const float3 shares) -> float4 { return float4(shares, luminance(shares)); }

inline auto imaging_glare::scattered(const float distance) const -> float3 {
    const float3 extinction(air.extinction);
    const float reached = is_surface(distance) ? distance : depth_background_limit;
    const auto compared = [&] {
        const float3 behind = fold(Steps<imaging_glare_lobe_limit>(spread.count), float3(0.0F), [&](const uint index, const float3 held) { return held + float3(spread.lobes[index].share); });
        const auto taken = [&](const float meters) { return metal::mix(-expm1(-extinction * meters), float3(1.0F), behind); };
        return safe_div(taken(reached), taken(air.distance));
    };
    return metal::any(extinction > 0.0F) ? compared() : float3(1.0F);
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
    const float3 depth = float3(air.extinction) * air.distance;
    const auto behind = [&] {
        const imaging_glare_lobe lobe = spread.lobes[index];
        return with<&imaging_glare_lobe::share>(lobe, packed_float3(float3(lobe.share) * metal::exp(-depth)));
    };
    const auto turned = [&] {
        const float3 once = depth * metal::exp(-depth);
        const float3 more = metal::max(-expm1(-depth) - once, 0.0F);
        const float times = depth.g > 0.05F ? (depth.g - once.g) / more.g : 2.0F + depth.g / 3.0F;
        const float asymmetry = index > count ? metal::powr(air.asymmetry, times) : air.asymmetry;
        return imaging_glare_lobe{index > count ? more : once, 0.5F * radian * (1.0F - asymmetry) * metal::rsqrt(asymmetry), 3.0F, 0.0F, 0.0F};
    };
    return index < count ? behind() : turned();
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
    const float3 kept = highlights_raised(base, highlights).rgb * (placed ? 1.0F : metal::saturate(1.0F - arriving.a * occlusion)) - moved;
    return highlights_lowered(float4(kept + float3(tint) * gained, base.a), highlights);
}
#endif
