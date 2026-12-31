#pragma once

#include "data/parameters/parameter.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/transfers.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_edge_search_limit = 255U, imaging_noise_most_sizes = 12U, imaging_noise_side = 32U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_restoration_role : uint32_t {
    imaging_restoration_role_picture MEANING("Picture in linear light, premultiplied"),
    imaging_restoration_role_restored
} imaging_restoration_role;

// --- [NOISE]

typedef struct imaging_noise_profile {
    float shot PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Variance added for each unit of light, from counting photons") USUAL(0.0001F, 0.01F);
    float read PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Variance without light, from the electronics") USUAL(0.0F, 0.0001F);
} imaging_noise_profile;

typedef struct imaging_noise_measurement {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture smooth enough to show noise alone");
    float clipping PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light at which a channel stops recording") USUAL(1.0F, 16.0F);
} imaging_noise_measurement;

typedef struct imaging_noise_reduction {
    imaging_noise_profile noise MEANING("Noise of the picture, unless a measurement is bound");
    uint32_t measured MEANING("1 reads the noise a measurement found");
    float luminance PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Strength on light and dark in deviations of the noise, 0 leaves it alone") USUAL(0.0F, 2.0F);
    float chroma PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Strength on color in deviations of the noise, 0 leaves it alone") USUAL(0.0F, 4.0F);
} imaging_noise_reduction;

typedef enum __attribute__((enum_extensibility(closed))) imaging_noise_role : uint32_t {
    imaging_noise_role_picture MEANING("Picture in linear light, premultiplied"),
    imaging_noise_role_profile MEANING("A row reusable across pictures with the same noise. The first texel holds measured or supplied shot in red and read in green. Each following texel holds "
                                       "light power in red and color power in green, finest size first and zero for sizes beyond the picture"),
    imaging_noise_role_strength MEANING("Times both strengths at each place, in red, at any size. 1 everywhere where nobody supplies it, and 0 leaves a place as it is"),
    imaging_noise_role_quiet
} imaging_noise_role;

typedef struct SUBJECT(quality) imaging_noise {
    imaging_noise_reduction reduction;
    imaging_noise_measurement measurement;
    uint32_t levels PARAMETER(parameter_unit_one, 1, imaging_noise_most_sizes, "Sizes of grain treated, each twice as coarse as the one before") USUAL(3, 6);
} imaging_noise;

static_assert(sizeof(imaging_noise_profile) == 8U && alignof(imaging_noise_profile) == 4U);
static_assert(sizeof(imaging_noise_measurement) == 8U && alignof(imaging_noise_measurement) == 4U);
static_assert(sizeof(imaging_noise_reduction) == 20U && alignof(imaging_noise_reduction) == 4U);
static_assert(sizeof(imaging_noise) == 32U && alignof(imaging_noise) == 4U);

// --- [DEFECTS]

typedef struct imaging_defect_search {
    imaging_light_weights light;
    float threshold PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "How far a defect stands beyond its bounds before it counts") USUAL(0.05F, 1.0F);
    float softness PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Rise over which a mark comes in") USUAL(0.0F, 0.5F);
    float reach PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Pixels around a defect whose texture it is compared with") USUAL(4.0F, 32.0F);
    float isolation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Times the surrounding texture a defect has to stand out, where 0 takes every spot") USUAL(0.0F, 4.0F);
    float dark PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which dark defects are marked, dust and dirt on a print");
    float bright PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which bright defects are marked, scratches and dirt on a negative");
} imaging_defect_search;

typedef enum __attribute__((enum_extensibility(closed))) imaging_defects_role : uint32_t {
    imaging_defects_role_picture MEANING("Picture in linear light, premultiplied"),
    imaging_defects_role_before MEANING("The same place in the frame before. Without both frames the picture with its small spots taken away bounds it"),
    imaging_defects_role_after,
    imaging_defects_role_before_motion MEANING("Pixels from each place to where the frame before shows it, with confidence in the third lane, as optical flow writes them. Where that is low the "
                                               "picture without its small spots stands in, and without them the frame lies as this one does"),
    imaging_defects_role_after_motion,
    imaging_defects_role_kept MEANING("Share of each place kept out of the search, in red, at any size. No mark grows into it"),
    imaging_defects_role_marks MEANING("Dark defects in red, bright ones in green and either in alpha, as the holes of a repair")
} imaging_defects_role;

typedef struct SUBJECT(quality) imaging_defects {
    imaging_defect_search search;
    float spots PARAMETER(parameter_unit_pixel, 0.0F, 16384.0F, "Radius of the widest spot found in a picture alone") USUAL(1.0F, 6.0F);
    float growth PARAMETER(parameter_unit_pixel, 0.0F, 16384.0F, "Width by which each mark is widened") USUAL(1.0F, 3.0F);
} imaging_defects;

static_assert(sizeof(imaging_defect_search) == 36U && alignof(imaging_defect_search) == 4U);
static_assert(sizeof(imaging_defects) == 44U && alignof(imaging_defects) == 4U);

// --- [FRINGES]

typedef struct imaging_fringe_removal {
    imaging_light_weights light;
    float radius PARAMETER(parameter_unit_pixel, 0x1p-126F, __FLT_MAX__, "Reach of the fringe in pixels") USUAL(1.0F, 8.0F);
    float contrast PARAMETER(parameter_unit_stop, 0x1p-126F, __FLT_MAX__, "Stops across an edge that count as a full edge") USUAL(0.5F, 4.0F);
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fringe removed");
    float hue PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Center of the hues removed in turns, where 0 is red") USUAL(0.0F, 1.0F);
    float width PARAMETER(parameter_unit_one, 0x1p-126F, 0.5F, "Hues removed on each side in turns. 0.5 takes every hue") USUAL(0.05F, 0.5F);
} imaging_fringe_removal;

static_assert(sizeof(imaging_fringe_removal) == 32U && alignof(imaging_fringe_removal) == 4U);

// --- [FLICKER]

typedef enum __attribute__((enum_extensibility(closed))) imaging_flicker_role : uint32_t {
    imaging_flicker_role_picture MEANING("Picture in linear light, premultiplied"),
    imaging_flicker_role_levels MEANING("Exposure of each area of the whole picture in stops, in red, at any size"),
    imaging_flicker_role_steady MEANING("The exposure those areas hold over time, the same way"),
    imaging_flicker_role_restored
} imaging_flicker_role;

typedef struct imaging_flicker_removal {
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the difference to the steady level removed");
    float limit PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Greatest correction in stops") USUAL(0.0F, 2.0F);
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture where this one is a part of it, 0 where it is all of it");
} imaging_flicker_removal;

static_assert(sizeof(imaging_flicker_removal) == 24U && alignof(imaging_flicker_removal) == 4U);

// --- [ALIASING]

typedef enum __attribute__((enum_extensibility(closed))) imaging_antialiasing_role : uint32_t {
    imaging_antialiasing_role_picture,
    imaging_antialiasing_role_kept MEANING("Share of each place that stays as it is, in red, at any size"),
    imaging_antialiasing_role_smooth
} imaging_antialiasing_role;

typedef struct imaging_antialias {
    imaging_light_weights light MEANING("Shares of the channels in the light whose steps are edges");
    float threshold PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Contrast of display codes above which a step is an edge") USUAL(0.02F, 0.25F);
    uint32_t search PARAMETER(parameter_unit_one, 0, imaging_edge_search_limit, "Pixels walked along an edge to find its ends") USUAL(4, 32);
    uint32_t encoded MEANING("1 for a picture in display codes, 0 for linear light");
} imaging_antialias;

static_assert(sizeof(imaging_antialias) == 24U && alignof(imaging_antialias) == 4U);

// --- [BANDING]

typedef struct imaging_deband {
    float radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Pixels over which a step between two codes is spread") USUAL(4.0F, 64.0F);
    float threshold PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Relative contrast above which a step is an edge and stays") USUAL(0.0F, 0.05F);
    float dither PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Grain added in steps of the code, 0 for none") USUAL(0.0F, 2.0F);
    float step PARAMETER(parameter_unit_one, 0.0F, 1.0F, "One step of the code the picture is stored in, as a share of its whole range: 1 / 255 for 8 bits, 1 / 1023 for 10") USUAL(0.0F, 0.04F);
} imaging_deband;

typedef struct imaging_debanding {
    imaging_deband deband;
    shading_transfer output MEANING("Curve from light to the code the picture is stored in. Contrast and grain are counted in that code. The linear one is for a picture that holds codes already");
    shading_kernel_origin origin MEANING("Pixel of the whole picture at the first pixel of this one, so that a part of it takes the grain of the whole");
} imaging_debanding;

static_assert(sizeof(imaging_deband) == 16U && alignof(imaging_deband) == 4U);
static_assert(sizeof(imaging_debanding) == 256U && alignof(imaging_debanding) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_noise_plan(
    const imaging_noise* _Nonnull noise, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t imaging_defects_plan(
    const imaging_defects* _Nonnull defects, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that blend the stairs along edges by the length of each step") size_t imaging_antialiasing_plan(
    const imaging_antialias* _Nonnull edges, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that evens the steps a code leaves in smooth light") RECORD(imaging_restoration_role) size_t
    imaging_debanding_plan(const imaging_debanding* _Nonnull debanding, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that takes the colored fringe of a lens off the edges") RECORD(imaging_restoration_role) size_t imaging_fringe_removal_plan(
    const imaging_fringe_removal* _Nonnull fringes, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that brings the areas of a picture to the exposure they hold over time") size_t imaging_flicker_plan(
    const imaging_flicker_removal* _Nonnull flicker, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::float3x3 rgb_to_opponent(float3(1.0F / 3.0F, 0.5F, 0.25F), float3(1.0F / 3.0F, 0.0F, -0.5F), float3(1.0F / 3.0F, -0.5F, 0.25F));
constexpr constant metal::float3x3 opponent_to_rgb(float3(1.0F), float3(1.0F, 0.0F, -1.0F), float3(2.0F / 3.0F, -4.0F / 3.0F, 2.0F / 3.0F));
constexpr constant float3 opponent_variance(1.0F / 3.0F, 1.0F / 2.0F, 3.0F / 8.0F);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NOISE]

static inline auto noise_bounded(const float2 found) -> imaging_noise_profile { return {metal::max(found.x, 0.0F), metal::max(found.y, FLT_EPSILON * FLT_EPSILON)}; }

static inline auto stabilized(const float3 light, const imaging_noise_profile noise) -> float3 {
    return 2.0F * light / (metal::sqrt(noise.shot * metal::abs(light) + noise.read) + metal::sqrt(noise.read));
}

static inline auto unstabilized(const float3 level, const imaging_noise_profile noise) -> float3 { return level * (0.25F * noise.shot * metal::abs(level) + metal::sqrt(noise.read)); }

// --- [ALIASING]

static inline auto edge_signal(const float4 color, const imaging_antialias record) -> float2 {
    const float coverage = association(color.a);
    const float3 straight = color.rgb / coverage;
    return float2(record.light(record.encoded != 0U ? straight : srgb_encoded(straight)) * coverage, color.a);
}

template <typename Signal, typename Color, typename Protection>
static inline auto antialiased(const Signal signal, const Color color, const Protection protection, const float2 point, const float pixel, const imaging_antialias record) -> float4 {
    const float2 x(pixel, 0.0F);
    const float2 y = x.yx;
    const float2 middle = signal(point);
    const metal::float2x4 around = metal::transpose(metal::float4x2(signal(point - x), signal(point + x), signal(point - y), signal(point + y)));
    const metal::float2x4 change(metal::abs(around[0] - middle.x), metal::abs(around[1] - middle.y));
    const auto peak = [](const float4 value) { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); };
    const bool opaque = peak(change[1]) <= peak(change[0]);
    const float4 contrast = opaque ? change[0] : change[1];
    const float4 levels = opaque ? around[0] : around[1];
    const float mid = opaque ? middle.x : middle.y;
    const bool2 first = contrast.xz > contrast.yw;
    const float2 sides = metal::max(contrast.xz, contrast.yw);
    const float2 beyond = metal::select(levels.yw, levels.xz, first);
    const float2 beside = first.x ? -x : x;
    const float2 above = first.y ? -y : y;
    const bool upright = sides.x > sides.y;
    const float2 across = upright ? beside : above;
    const float strongest = metal::max(sides.x, sides.y);
    const float exposed = strongest > metal::max(record.threshold, 0.0F) ? 1.0F - metal::saturate(protection(point)) : 0.0F;
    const auto blended = [&] {
        const float span = 1.0F / ((upright ? beyond.x : beyond.y) - mid);
        const auto crossed = [&](const float2 at) { return (signal(at)[opaque ? 0 : 1] - mid) * span; };
        const Steps<imaging_edge_search_limit> search(metal::max(record.search, 1U));
        struct Edge_end {
            float distance;
            float shift;
        };
        const auto traced = [&](const float2 step, const auto shifted) {
            return fold(
                search,
                Edge_end{0.0F, 0.0F},
                [&](const uint index, const Edge_end held) {
                    const float shift = shifted(point + float(index + 1U) * step);
                    return Edge_end{held.distance + float(shift == 0.0F), shift};
                },
                [](const Edge_end end) { return end.shift == 0.0F; });
        };
        const auto straight = [&] {
            const auto followed = [&](const float2 along) {
                return traced(along, [&](const float2 at) {
                    const float2 pair(crossed(at), crossed(at + across));
                    const auto stepped = [&] { return crossed(at - across) > 0.5F && crossed(at - across - along) < 0.5F ? 0.0F : metal::saturate(pair.x + pair.y - 1.0F); };
                    return pair.y - pair.x < 0.5F ? 1.0F + stepped() : 0.0F;
                });
            };
            const Edge_end before = followed(-across.yx);
            const Edge_end after = followed(across.yx);
            const Edge_end nearest = before.distance < after.distance ? before : after;
            return metal::max(nearest.shift - 1.0F, 0.0F) * metal::saturate(0.5F - (nearest.distance + 0.5F) / (before.distance + after.distance + 1.0F));
        };
        const auto climbed = [&](const float2 forward, const float2 outward) {
            return traced(forward, [&](const float2 at) { return crossed(at) > 0.5F ? 0.5F : crossed(at + outward) < 0.5F ? -0.5F : 0.0F; });
        };
        const auto diagonal = [&] {
            const Edge_end before = climbed(beside - above, beside);
            const Edge_end after = climbed(above - beside, above);
            const float place = (before.distance + 0.5F) / (before.distance + after.distance + 1.0F);
            const float leg = metal::saturate(0.5F + metal::abs(1.0F - 2.0F * place) * (place < 0.5F ? before.shift : after.shift));
            return float2(0.5F * leg * leg, before.distance + after.distance);
        };
        const bool cornered = metal::min(sides.x, sides.y) > 0.5F * strongest && crossed(point + beside + above) > 0.5F && crossed(point - beside - above) < 0.5F;
        const float2 slanted = cornered ? diagonal() : float2(0.0F);
        const bool sloped = slanted.y >= 2.0F;
        const float share = sloped ? slanted.x : straight();
        const float mask = share > 0.0F ? metal::min(exposed, 1.0F - metal::saturate(protection(point + across))) : 0.0F;
        const auto joined = [&](const float4 one, const float4 other, const float amount) {
            const auto decoded = [](const float4 stored) { return map_unpremultiplied(stored, [](const float3 rgb) { return srgb_decoded(rgb); }); };
            const auto linear = [&] { return map_unpremultiplied(metal::mix(decoded(one), decoded(other), amount), [](const float3 rgb) { return srgb_encoded(rgb); }); };
            return record.encoded != 0U && amount > 0.0F ? linear() : metal::mix(one, other, amount);
        };
        return joined(color(point), sloped ? 0.5F * (color(point + beside) + color(point + above)) : color(point + across), share * mask);
    };
    return exposed > 0.0F ? blended() : color(point);
}

// --- [BANDING]

template <typename Tap>
static inline auto debanded(const Tap tap, const float2 position, const int2 pixel, const imaging_deband record) -> float4 {
    const float4 center = tap(position);
    const bool smooth = record.radius > 0.0F && record.threshold > 0.0F;
    const auto restored = [&] {
        const float coverage = association(center.a);
        const float3 base = center.rgb / coverage;
        const Sample_sequence draws = sample_sequence(uint2(pixel), 0U, 0U);
        const Steps<uint(FLT_MANT_DIG)> octaves(metal::max(metal::ceil(metal::log2(record.radius)), 1.0F));
        const auto leveled = [&](const uint step, const float3 held) {
            const uint octave = octaves.count - 1U - step;
            const float2 draw = draws(0U, octave + 1U).square;
            const float2 offset = record.radius * metal::exp2(-draw.y - float(octave)) * bearing(0.5F * M_PI_F * draw.x);
            const float2 turned(-offset.y, offset.x);
            const float4 mean = 0.25F * (tap(position + offset) + tap(position - offset) + tap(position + turned) + tap(position - turned));
            const float3 color = mean.rgb / metal::max(mean.a, FLT_MIN);
            const float3 change = metal::abs(color - base);
            const float contrast = metal::max(metal::max3(change.r, change.g, change.b), metal::abs(mean.a - center.a));
            return metal::mix(held, color, 1.0F - smootherstep(0.0F, record.threshold, contrast));
        };
        const float3 level = smooth ? fold(octaves, base, leveled) : base;
        const float grain = record.dither != 0.0F ? record.dither * record.step * triangular_quantile(draws(0U).scalar()) : 0.0F;
        return float4(metal::clamp(level + grain, metal::min(level, 0.0F), metal::max(level, 1.0F)) * coverage, center.a);
    };
    return center.a > 0.0F && (smooth || record.dither != 0.0F) ? restored() : center;
}

#endif
