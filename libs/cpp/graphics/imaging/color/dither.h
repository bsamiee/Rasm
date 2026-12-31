#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/transfers.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

#include "step_arguments.h"
#include "tone.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_dither_constant_plates = 1 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MASKS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_noise_mask_domain : uint32_t {
    imaging_noise_mask_domain_uniform MEANING("Four numbers from 0 to 1, each as likely as the next"),
    imaging_noise_mask_domain_triangular MEANING("Four numbers from -1 to 1, likeliest at 0, as a dither before rounding takes them"),
    imaging_noise_mask_domain_normal MEANING("Four numbers spread as a bell around 0, with a standard deviation of 1"),
    imaging_noise_mask_domain_disc MEANING("Two points spread evenly over a circle of radius 1"),
    imaging_noise_mask_domain_hemisphere MEANING("Direction above a surface, z outward, as likely as a matte surface sends light there"),
    imaging_noise_mask_domain_sphere MEANING("Direction to any side, each as likely as the next")
} imaging_noise_mask_domain;

typedef enum __attribute__((enum_extensibility(closed))) imaging_noise_mask_limit : uint32_t {
    imaging_noise_mask_limit_texels = 1U << 16U,
    imaging_noise_mask_limit_visits = 1U << 20U,
    imaging_noise_mask_limit_steps = 64U,
    imaging_noise_mask_limit_threads = 256U
} imaging_noise_mask_limit;

typedef struct imaging_noise_mask {
    imaging_noise_mask_domain domain MEANING("Spread of the values, or the shape their directions fill");
    uint32_t frames PARAMETER(parameter_unit_one, 1U, 256U, "Masks stacked down the picture, even from frame to frame as well") USUAL(1U, 64U);
    uint32_t seed SEED("Order of the texels");
    float spread PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Deviation in texels of the space a value keeps free around it") USUAL(1.0F, 3.0F);
    float persistence PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Deviation in frames of the time it keeps free") USUAL(1.0F, 3.0F);
} imaging_noise_mask;

typedef struct imaging_noise_mask_pass {
    imaging_noise_mask mask;
    uint32_t first MEANING("Texels ranked before this command");
    uint32_t steps MEANING("Texels this command ranks");
} imaging_noise_mask_pass;

// --- [ROUNDING]

typedef enum __attribute__((enum_extensibility(closed))) imaging_diffusion_front : uint32_t {
    imaging_diffusion_front_rows MEANING("Rows an error passes through before the front it runs in meets the next one") = 16U,
    imaging_diffusion_front_run MEANING("Pixels of a row that pass errors on to each other") = 8U,
    imaging_diffusion_front_line MEANING("Pixels that do so in the rows where fronts open and meet") = 32U
} imaging_diffusion_front;

typedef enum __attribute__((enum_extensibility(closed))) imaging_dither_palette_limit {
    imaging_dither_palette_limit_mixture = 8U,
    imaging_dither_palette_limit_weights = 64U,
    imaging_dither_palette_limit_cached = 256U,
    imaging_dither_palette_limit_entries = 1U << 16U
} imaging_dither_palette_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_threshold : uint32_t {
    imaging_threshold_screen MEANING("A supplied screen of offsets around 0, the same for every channel"),
    imaging_threshold_picture MEANING("A supplied picture of thresholds from 0 to 1, one for each channel"),
    imaging_threshold_masks,
    imaging_threshold_dispersed,
    imaging_threshold_sequence,
    imaging_threshold_white
} imaging_threshold;

typedef struct SUBJECT(pattern) imaging_dither_thresholds {
    shading_texture_table thresholds MEANING("One screen of offsets around 0, or noise masks of 4 channels stacked by frame. Without it a step of a color program reads them in the first table behind "
                                             "its record, and the light of the colors it paints in, if any, in the second");
    uint32_t period MEANING("Frame of a noise, or draw of the place a screen starts at. 0 keeps a screen in its corner");
    uint32_t frames MEANING("Masks stacked down the thresholds");
    uint32_t doublings PARAMETER(parameter_unit_one, 0.0F, 11.0F, "Doublings of a dispersed screen from one pixel, 3 for the screen of 8 by 8");
    imaging_threshold source MEANING("A supplied screen or noise mask, a dispersed screen, a sampling sequence or white noise");
    float cell PARAMETER(parameter_unit_one, 1.0F, 256.0F, "Side in pixels of the square that shares one threshold");
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one, so parts drawn one by one meet without a seam");

#ifdef __METAL_VERSION__
    template <typename Screen>
    auto threshold(const uint2 position, const Screen screen) const -> float3 {
        const uint2 at = uint2(graphics::shading::sample_position(position + uint2(origin.x, origin.y)) / metal::max(cell, 1.0F));
        const uint2 start = metal::select(uint2(0U), pcg(uint3(period, 0U, 0U)).xy >> 16U, period != 0U);
        switch (source) {
        case imaging_threshold_screen:
        case imaging_threshold_picture: {
            const uint2 extent = texture_extent(screen);
            const auto sampled = [&] {
                const float3 value = screen.read((at + start) % extent).rgb;
                return source == imaging_threshold_screen ? value.xxx : value - 0.5F;
            };
            return metal::all(extent > 0U) ? sampled() : float3(0.0F);
        }
        case imaging_threshold_masks: {
            const uint count = metal::max(frames, 1U);
            return screen.get_width() > 0U && screen.get_height() >= count ? blue_noise(screen, count, at, period, 0U).xyz - 0.5F : float3(0.0F);
        }
        case imaging_threshold_dispersed:
            return float3(bayer_threshold(at + start, doublings) - 0.5F);
        case imaging_threshold_sequence:
            return sample_sequence(at, period, 0U).triple(0U) - 0.5F;
        case imaging_threshold_white:
            return unit_draws(pcg(uint3(at, period))) - 0.5F;
        }
    }

    auto operator()(const uint2 position) const -> float3 { return threshold(position, thresholds); }
#endif
} imaging_dither_thresholds;

typedef struct SUBJECT(pattern) imaging_quantized {
    float max_code PARAMETER(parameter_unit_one, 1.0F, 65535.0F, "Highest code of a channel, one below its number of levels. A palette takes its place");
    float amount PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width of the dither in steps, where 1 keeps the mean light, or the share of an error that is passed on") USUAL(0.0F, 1.0F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of triangular noise, which looks equally strong at every level and shifts the mean light slightly");
    float kept_hue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hue that rounding of single channels may not turn");
    shading_transfer curve MEANING("Curve of the picture's codes. Errors and distances of color are measured in the light behind them");
    uint32_t mixture PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Colors of a palette whose mean stands for one, in place of the nearest shifted by the dither. 0 and 1 take the nearest");
    imaging_dither_thresholds dither;

#ifdef __METAL_VERSION__
    auto light(const float3 code) const -> float3 { return transfer_applied(code, &curve, true); }

    auto lifted(const float3 color, const float levels, const float3 offset) const -> float3 {
        const float3 code = levels * metal::saturate(color);
        const float3 room = metal::saturate(2.0F * metal::min(code, levels - code));
        return amount * metal::mix(offset, triangular_quantile(offset + 0.5F), evenness * room);
    }

    template <typename Decode>
    auto operator()(const float3 color, const float3 offset, const thread Decode& decode) const -> float3 {
        const float3 coded = quantized(color, max_code, lifted(color, max_code, offset), decode);
        return kept_hue > 0.0F ? Hue_preservation::applied(color, coded, kept_hue) : coded;
    }

    auto operator()(const float3 color, const float3 offset) const -> float3 {
        return (*this)(color, offset, [&](const float3 code) { return light(code); });
    }
#endif
} imaging_quantized;

typedef struct SUBJECT(pattern) imaging_error_diffusion {
    float weights PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of an error that each later neighbor takes, row by row. The first row starts with the pixels before this one and itself, as zeros. Shares below 1 in all lose the rest, which raises "
        "the contrast")[imaging_dither_palette_limit_weights];
    uint32_t columns PARAMETER(parameter_unit_one, 0U, 16U, "Weights in a row. 0 passes nothing on and rounds by thresholds");
    uint32_t offset PARAMETER(parameter_unit_one, 0U, 15U, "Column of the pixel itself among the weights");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Random part of the threshold, which breaks up worms") USUAL(0.0F, 0.4F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Pull of a printed dot on its neighbors, which joins single dots into grains");
    uint32_t seed SEED("Random part of the thresholds");
} imaging_error_diffusion;

typedef struct SUBJECT(pattern) imaging_dither {
    imaging_quantized rounding MEANING("Levels, strength and source of the thresholds. Its pictures are the roles");
    imaging_error_diffusion errors MEANING("How errors pass on, in place of thresholds");
    imaging_noise_mask mask MEANING("How a noise mask is made");
    uint32_t mask_side PARAMETER(parameter_unit_one, 8U, 256U, "Pixels along a side of a noise mask that is made") USUAL(64U, 128U);
} imaging_dither;

typedef struct imaging_diffusion_pass {
    uint32_t distance MEANING("Rows from the line where a front opened to those this pass rounds");
    uint32_t run MEANING("0 for the run that measures the error each place carries, 1 for the one that prints");
    uint32_t rows MEANING("Rows the weights cover");
    uint32_t sides MEANING("Rows it rounds beside each line, one where fronts open and meet and two between");
    uint32_t length MEANING("Pixels of a row that pass errors on to each other");
    packed_float2 ratio MEANING("Pixels of the separations one dot of a whole plate covers, across and down");
} imaging_diffusion_pass;

static_assert(sizeof(imaging_noise_mask) == 20U && alignof(imaging_noise_mask) == 4U && sizeof(imaging_noise_mask_pass) == 28U && alignof(imaging_noise_mask_pass) == 4U);
static_assert(sizeof(imaging_error_diffusion) == 276U && alignof(imaging_error_diffusion) == 4U && sizeof(imaging_dither) == 600U && alignof(imaging_dither) == 8U);
static_assert(sizeof(imaging_diffusion_pass) == 28U && sizeof(imaging_dither_palette_limit) == 4U && sizeof(imaging_threshold) == 4U);
static_assert(sizeof(imaging_dither_thresholds) == 40U && alignof(imaging_dither_thresholds) == 8U);
static_assert(sizeof(imaging_quantized) == 296U && alignof(imaging_quantized) == 8U && __builtin_offsetof(imaging_quantized, dither) == 256U);

#ifndef __METAL_VERSION__

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_dither_role : uint32_t {
    imaging_dither_role_scene MEANING("Picture to round, as codes of the stated curve, premultiplied by its coverage"),
    imaging_dither_role_picture MEANING("The finished picture"),
    imaging_dither_role_palette MEANING("Colors to paint in, one a texel. Without it each channel rounds to its own levels"),
    imaging_dither_role_thresholds MEANING("Screen, picture or noise mask the thresholds come from. A mask nobody supplies is made once and kept")
} imaging_dither_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_noise_mask_role : uint32_t {
    imaging_noise_mask_role_mask MEANING("Four independent masks in the channels, or directions, with the frames one below the other. It repeats at its edges and over its frames"),
    imaging_noise_mask_role_ranks MEANING("Order of the texels, which masks of any domain are made from")
} imaging_noise_mask_role;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Rounds a picture to few levels or the colors of a palette and hides the steps in noise, a screen or passed-on errors") size_t imaging_dither_plan(
    const imaging_dither* _Nonnull dither, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Makes noise whose neighbors differ as much as they can, so the eye finds no grain or pattern in it") size_t imaging_noise_mask_plan(
    const imaging_noise_mask* _Nonnull mask, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PALETTES]

template <uint Capacity, typename Transform>
[[gnu::always_inline]] inline auto cached_table(threadgroup float4 (&held)[Capacity], const shading_texture_table table, const Worker worker, const Transform transform_entry) {
    each_share<Capacity>(metal::is_null_texture(table) ? 0U : metal::min(table_size(table), Capacity), worker, [&](const uint at) { held[at] = transform_entry(table_entry(table, at)); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [table, transform_entry, cached = &held[0]](const uint at) { return at < Capacity ? cached[at] : transform_entry(table_entry(table, at)); };
}

template <uint Most = imaging_dither_palette_limit_entries, typename Distance>
[[gnu::always_inline]] inline auto nearest_entry(const uint entries, const Distance distance) -> uint {
    return uint(fold(Steps<Most>(entries), float2(0.0F, INFINITY), [&](const uint index, const float2 held) {
        const float separation = distance(index);
        return separation < held.y ? float2(float(index), separation) : held;
    }).x);
}

template <typename Light, typename Seen>
[[gnu::always_inline]] inline auto palette_entry(const imaging_quantized& settings, const float3 color, const uint colors, const float3 offset, const Light light, const Seen seen) -> uint {
    const auto nearest = [&]() {
        const float levels = metal::max(metal::powr(float(colors), 1.0F / 3.0F) - 1.0F, 1.0F);
        const float3 sought = rgb_to_oklab(settings.light(color + settings.lifted(color, levels, offset) / levels));
        return nearest_entry(colors, [&](const uint at) { return metal::distance_squared(sought, seen(at)); });
    };
    const auto mixed = [&]() __attribute__((always_inline)) {
        constexpr uint most = imaging_dither_palette_limit_mixture;
        struct Part {
            uint entry;
            float luma;
        };
        metal::array<Part, most> parts;
        const uint count = metal::min(settings.mixture, most);
        const float3 goal = settings.light(color);
        fold(Steps<most>(count), float3(0.0F), [&](const uint part, const float3 owed) {
            const float3 sought = rgb_to_oklab(goal + settings.amount * owed);
            const uint found = nearest_entry<imaging_dither_palette_limit_cached>(
                metal::min(colors, uint(imaging_dither_palette_limit_cached)), [&](const uint at) { return metal::distance_squared(sought, seen(at)); });
            const float3 taken = light(found);
            parts[part] = {found, luminance(taken)};
            return owed + goal - taken;
        });
        const uint wanted = metal::min(uint((offset.x + 0.5F) * float(count)), count - 1U);
        return fold(Steps<most>(count), parts[0].entry, [&](const uint part, const uint held) {
            const Part own = parts[part];
            const uint darker =
                fold(Steps<most>(count), 0U, [&](const uint other, const uint sum) { return sum + uint(parts[other].luma < own.luma || (parts[other].luma == own.luma && other < part)); });
            return darker == wanted ? own.entry : held;
        });
    };
    return settings.mixture > 1U ? mixed() : nearest();
}

// --- [STEPS]

[[gnu::always_inline]] static inline auto quantized_applied(const float4 color, const float2 point, const imaging_quantized& settings, const Step_payload payload) -> float4 {
    const Table_texels palette = payload.table(1);
    const uint colors = palette.extent.x * palette.extent.y;
    const bool shifted = settings.amount != 0.0F || (colors > 0U && settings.mixture > 1U);
    const float3 offset = shifted ? settings.dither.threshold(uint2(point), payload.texels(settings.dither.thresholds)) : float3(0.0F);
    const auto light = [&](const uint at) { return float4(palette.texels[at]).rgb; };
    const auto painted = [&]() {
        const uint entry = palette_entry(settings, color.rgb, colors, offset, light, [&](const uint at) { return rgb_to_oklab(light(at)); });
        return transfer_applied(light(entry), &settings.curve, false);
    };
    return float4(colors > 0U ? painted() : settings(color.rgb, offset), color.a);
}

#endif
