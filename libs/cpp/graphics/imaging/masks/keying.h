#pragma once

#include "graphics/imaging/color/measures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_peak_key_role : uint32_t {
    imaging_peak_key_role_picture MEANING("Picture the peaks are found in, linear and premultiplied"),
    imaging_peak_key_role_matte MEANING("Where a peak stands, from 0 to 1 in one lane")
} imaging_peak_key_role;

typedef struct SUBJECT(color) imaging_peak_key {
    Light_weights light;
    float size PARAMETER(parameter_unit_pixel, 0x1p-20F, __FLT_MAX__, "Radius of the largest peak. Smaller ones are found down to an eighth of it") USUAL(4.0F, 64.0F);
    float stops PARAMETER(parameter_unit_stop, -__FLT_MAX__, __FLT_MAX__, "Stops a peak stands above its surroundings") USUAL(0.0F, 6.0F);
    float within PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Stops below the brightest light a peak can still be") USUAL(0.0F, 12.0F);
} imaging_peak_key;

typedef enum __attribute__((enum_extensibility(closed))) imaging_screen_key_limit : uint32_t { imaging_screen_key_limit_backings = 4U } imaging_screen_key_limit;

typedef struct SUBJECT(color) imaging_screen_key {
    metal_table_texture plate MEANING("The backing alone, lit as it is in the shot, at any size. None keys by the colors below");
    metal_table_texture ground MEANING("Light the new ground throws on the subject, as a blurred picture of it gives, at any size. None takes the light below");
    metal_table_texture core MEANING("Where everything is subject whatever its color, in red");
    metal_table_texture holdout MEANING("Where nothing is, in red, as for a rig beyond the edge of the screen");
    packed_float3 backings MEANING("Light of up to four backings. A pixel is keyed by the one it holds most of")[imaging_screen_key_limit_backings];
    uint32_t count;
    packed_float3 light MEANING("Light the new ground throws on the subject, the same everywhere");
    float balance PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Where the backing's own channel starts to stand out, from the lesser of the other two at 0 to the greater at 1. 0 lets more of the backing through glass and smoke, 1 keeps yellows and cyans "
        "whole");
    float subject PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backing up to which a pixel is all subject") USUAL(0.0F, 0.2F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backing from which a pixel is nothing else") USUAL(0.8F, 1.0F);
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backing's light taken off the subject, which gets as much of the new ground's in its place");
} imaging_screen_key;

typedef struct Threshold_matte {
    packed_float4 foreground MEANING("Light where the level passes, premultiplied");
    packed_float4 background MEANING("Light where it does not, premultiplied");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Level at which the light passes");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Level on each side of the threshold over which the two mix") USUAL(0.0F, 0.25F);
    packed_float3 luminance;
} Threshold_matte;

static_assert(sizeof(imaging_peak_key) == 24U && alignof(imaging_peak_key) == 4U && sizeof(imaging_peak_key_role) == 4U);
static_assert(sizeof(imaging_screen_key) == 112U && alignof(imaging_screen_key) == 8U && __builtin_offsetof(imaging_screen_key, count) == 80U);
static_assert(sizeof(Threshold_matte) == 52U && alignof(Threshold_matte) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Finds highlights by how far they stand above their surroundings, taken at four sizes") size_t imaging_peak_key_plan(
    const imaging_peak_key* _Nonnull key, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
template <typename Backing>
[[gnu::always_inline]] inline auto screen_keyed(const float4 color, const imaging_screen_key key, const Backing backing, const float3 thrown, const float core, const float holdout) -> float4 {
    struct Backed {
        float3 light;
        float share;
    };

    const float3 rgb = unpremultiply(color).rgb;
    const Backed most = fold(Steps<imaging_screen_key_limit_backings>(key.count), Backed{float3(0.0F), 0.0F}, [&](const uint index, const Backed held) {
        const float3 light = backing(index);
        const uint3 order = channel_order(light);
        const auto standing = [&](const float3 seen) {
            const float2 others(seen[order.y], seen[order.z]);
            return seen[order.x] - metal::mix(metal::min(others.x, others.y), metal::max(others.x, others.y), key.balance);
        };
        const float share = safe_div(standing(rgb), standing(light));
        return share > held.share ? Backed{light, share} : held;
    });
    const float through = linearstep(key.subject, metal::max(key.backing, key.subject + FLT_EPSILON), most.share) * (1.0F - core);
    const float received = metal::max(most.share - through, 0.0F);
    const float taken = through + received * metal::max(key.spill, through);
    const float3 left = metal::max(rgb - taken * most.light, metal::min(rgb, 0.0F)) + key.spill * received * (1.0F - through) * thrown;
    return (1.0F - holdout) * float4(association(color.a) * left, color.a * (1.0F - through));
}

[[gnu::always_inline]] inline auto screen_key_applied(const float4 color, const Step_site site, const imaging_screen_key key) -> float4 {
    const float2 share = site.point / site.extent;
    const auto read = [&](const metal_table_texture picture, const float3 absent) { return metal::is_null_texture(picture) ? absent : bilinear(picture, share * float2(texture_extent(picture))).rgb; };
    const bool plated = !metal::is_null_texture(key.plate);
    const float3 plate = read(key.plate, float3(0.0F));
    const imaging_screen_key keyed = plated ? with<&imaging_screen_key::count>(key, 1U) : key;
    const auto backing = [&](const uint index) { return plated ? plate : float3(key.backings[index]); };
    return screen_keyed(color, keyed, backing, read(key.ground, float3(key.light)), metal::saturate(read(key.core, float3(0.0F)).r), metal::saturate(read(key.holdout, float3(0.0F)).r));
}

inline auto matted(const Threshold_matte matte, const float level, const float alpha) -> float4 {
    const float share = smooth_edge(matte.threshold - matte.softness, matte.threshold + matte.softness, level);
    return metal::mix(float4(matte.background) * alpha, float4(matte.foreground), share);
}

inline auto threshold_matte_applied(const float4 color, const float2, const Threshold_matte matte) -> float4 { return matted(matte, luminance(color, float3(matte.luminance)), 1.0F) * color.a; }
#endif
