#pragma once

#include "graphics/imaging/color/measures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Noise_profile {
    float shot MEANING("Variance added for each unit of light, from counting photons");
    float read MEANING("Variance without light, from the electronics");
} Noise_profile;

typedef struct Noise_measurement {
    float share MEANING("Share of the picture smooth enough to show noise alone, 0 to 1");
    float clipping MEANING("Light at which a channel stops recording");
} Noise_measurement;

typedef struct Noise_reduction {
    Noise_profile noise MEANING("Noise of the picture, unless a measurement is bound");
    uint32_t measured MEANING("1 reads the noise a measurement found");
    float luminance MEANING("Strength on light and dark in deviations of the noise, 0 leaves it alone");
    float chroma MEANING("Strength on color in deviations of the noise, 0 leaves it alone");
} Noise_reduction;

typedef struct Defect_search {
    Light_weights light;
    float threshold MEANING("Stops a defect stands beyond its bounds before it counts");
    float softness MEANING("Stops over which a mark comes in");
    float reach MEANING("Pixels around a defect whose texture it is compared with");
    float isolation MEANING("Times the surrounding texture a defect has to stand out, where 0 takes every spot");
    float dark MEANING("Share in which dark defects are marked, dust and dirt on a print");
    float bright MEANING("Share in which bright defects are marked, scratches and dirt on a negative");
} Defect_search;

typedef enum __attribute__((enum_extensibility(closed))) imaging_noise_role : uint32_t {
    imaging_noise_role_picture MEANING("Picture in linear light, premultiplied"),
    imaging_noise_role_profile MEANING("One texel with the noise measured, shot in red and read in green"),
    imaging_noise_role_quiet
} imaging_noise_role;

typedef struct SUBJECT(quality) imaging_noise {
    Noise_reduction reduction;
    Noise_measurement measurement;
    uint32_t levels PARAMETER(parameter_unit_one, 1, 12, "Sizes of grain treated, each twice as coarse as the one before") USUAL(3, 6);
} imaging_noise;

typedef enum __attribute__((enum_extensibility(closed))) imaging_defects_role : uint32_t {
    imaging_defects_role_picture MEANING("Picture in linear light, premultiplied"),
    imaging_defects_role_before MEANING("The same place in the frame before. Without both frames the picture with its small spots taken away bounds it"),
    imaging_defects_role_after,
    imaging_defects_role_marks MEANING("Dark defects in red, bright ones in green and either in alpha, as the holes of a repair")
} imaging_defects_role;

typedef struct SUBJECT(quality) imaging_defects {
    Defect_search search;
    float spots PARAMETER(parameter_unit_pixel, 0.0F, 64.0F, "Radius of the widest spot found in a picture alone") USUAL(1.0F, 6.0F);
    float growth PARAMETER(parameter_unit_pixel, 0.0F, 64.0F, "Width by which each mark is widened") USUAL(1.0F, 3.0F);
} imaging_defects;

typedef struct Fringe_removal {
    Light_weights light;
    float radius MEANING("Reach of the fringe in pixels");
    float contrast MEANING("Stops across an edge that count as a full edge");
    float amount MEANING("Share of the fringe removed");
    float hue MEANING("Center of the hues removed in turns, where 0 is red");
    float width MEANING("Hues removed on each side in turns. 0.5 takes every hue");
} Fringe_removal;

typedef struct Flicker_removal {
    float amount MEANING("Share of the difference to the steady level removed");
    float limit MEANING("Greatest correction in stops");
} Flicker_removal;

static_assert(sizeof(Noise_profile) == 8U && alignof(Noise_profile) == 4U);
static_assert(sizeof(Noise_measurement) == 8U && alignof(Noise_measurement) == 4U);
static_assert(sizeof(Noise_reduction) == 20U && alignof(Noise_reduction) == 4U);
static_assert(sizeof(Defect_search) == 36U && alignof(Defect_search) == 4U);
static_assert(sizeof(imaging_noise) == 32U && alignof(imaging_noise) == 4U);
static_assert(sizeof(imaging_defects) == 44U && alignof(imaging_defects) == 4U);
static_assert(sizeof(Fringe_removal) == 32U && alignof(Fringe_removal) == 4U);
static_assert(sizeof(Flicker_removal) == 8U && alignof(Flicker_removal) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_noise_plan(
    const imaging_noise* _Nonnull noise, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t imaging_defects_plan(
    const imaging_defects* _Nonnull defects, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace restoration {

constexpr constant metal::float3x3 rgb_to_opponent(float3(1.0F / 3.0F, 0.5F, 0.25F), float3(1.0F / 3.0F, 0.0F, -0.5F), float3(1.0F / 3.0F, -0.5F, 0.25F));
constexpr constant metal::float3x3 opponent_to_rgb(float3(1.0F), float3(1.0F, 0.0F, -1.0F), float3(2.0F / 3.0F, -4.0F / 3.0F, 2.0F / 3.0F));

constexpr constant float3 opponent_variance(1.0F / 3.0F, 1.0F / 2.0F, 3.0F / 8.0F);

static inline auto stabilized(const float3 light, const Noise_profile noise) -> float3 { return 2.0F * light / (metal::sqrt(noise.shot * metal::abs(light) + noise.read) + metal::sqrt(noise.read)); }

static inline auto restored(const float3 level, const float kept, const Noise_profile noise) -> float3 {
    constexpr float onset = 1.16F;
    constexpr float excess = 1.53F;
    constexpr float masking = 27.0F;
    const float3 light = level * (0.25F * noise.shot * metal::abs(level) + metal::sqrt(noise.read));
    const float3 signal = metal::max(light, 0.0F);
    const float photon = noise.shot * noise.shot;
    const float3 few = excess * photon / (photon + signal * signal + masking * noise.read);
    return light + (1.0F - kept) * 0.25F * noise.shot * metal::precise::tanh(onset * signal / metal::sqrt(noise.shot * signal + noise.read)) * (1.0F + few);
}

}
#endif
