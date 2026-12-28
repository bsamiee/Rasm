#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/lowering.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [KEYS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_key_answer : uint32_t {
    imaging_key_answer_window MEANING("Whole between the bounds, with an edge of twice the softness centered on each"),
    imaging_key_answer_outside MEANING("Whole beyond the bounds, with the same edges"),
    imaging_key_answer_value MEANING("The measured value itself, held between 0 and 1")
} imaging_key_answer;

typedef struct imaging_key {
    uint32_t source MEANING("Field whose four lanes it measures, counted from 1: a picture, a matte, a depth, a normal, a noise or a stroke");
    imaging_measure measure;
    shading_color_alpha alpha MEANING("How those lanes hold color. Opaque where they hold numbers");
    imaging_light_weights light MEANING("Shares of the channels in light, or the axis a stored place or normal is measured along");
    uint32_t stops MEANING("1 to bound the measure in stops");
    imaging_key_answer answer;
    float low MEANING("Least value inside, in the unit of the measure. Negative infinity leaves it open");
    float high MEANING("Greatest value inside. A hue may run past 1 or start below 0");
    float softness MEANING("Half the width of each edge, in the unit of the measure. An edge finer than a pixel is as wide as what the pixel spans");
#ifdef __METAL_VERSION__
    auto level(float4 lanes) const -> float;
    auto answered(float value, float edge) const -> float;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} imaging_key;

// --- [CANVAS]

typedef struct imaging_canvas {
    packed_float2 extent PARAMETER(parameter_unit_drawing,
        0.0F,
        INFINITY,
        "Width and height of the picture in the lengths its fields are laid in, so a stroke drawn over a small proxy stands at the same place on the finished frame. 0 counts in pixels");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time its fields are read at");
    float shutter PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time over which they are averaged");
#ifdef __METAL_VERSION__
    auto lengths(float2 pixels) const -> float2;
    auto site(float2 at, float2 pixels) const -> Field_site;
#endif
} imaging_canvas;

static_assert(sizeof(imaging_key) == 44U && alignof(imaging_key) == 4U && __builtin_offsetof(imaging_key, light) == 12U && __builtin_offsetof(imaging_key, low) == 32U);
static_assert(sizeof(imaging_canvas) == 16U && alignof(imaging_canvas) == 4U && __builtin_offsetof(imaging_canvas, time) == 8U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(open))) imaging_selection_role : uint32_t {
    imaging_selection_role_picture MEANING("Picture the selection is made on. A field without a picture of its own reads its color at each pixel, as it does in a grade and a layer"),
    imaging_selection_role_matte MEANING("What is selected, from 0 to 1 in one lane. A grade, a blur, a sort and any number of layers read it"),
    imaging_selection_role_followed MEANING("First picture its fields read. The others take the roles after it, by their number in the chain")
} imaging_selection_role;

typedef struct imaging_selection {
    imaging_canvas canvas;
    const void* _Nullable fields MEANING("Chain whose first result is the selection, as field_graph_lower writes it with imaging_key_type as its first added type. Null selects everything");
} imaging_selection;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Type of imaging_key, for the graph of the fields a selection joins") const field_type* imaging_key_type(void);

[[gnu::nothrow]] MEANING("Pass that prepares a selection as a matte, once for everything that follows it") size_t imaging_selection_plan(
    const imaging_selection* selection, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Selection_picture {
    Texture_picture bound;
    float4 color;
    bool held;

    auto get_width(const uint level = 0U) const -> uint { return held ? 1U : bound.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return held ? 1U : bound.get_height(level); }

    auto get_num_mip_levels() const -> uint { return held ? 1U : bound.get_num_mip_levels(); }

    auto read(const uint2 at, const uint level = 0U) const -> float4 { return held ? color : bound.read(at, level); }
};

struct Selection_host {
    Field_textures textures;
    float4 under;
    metal::float3x2 piece = metal::float3x2(float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(0.0F));

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Selection_picture { return {textures.picture(slot), under, slot == 0U}; }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const auto turned = [&](const float3 way) { return float3(piece[0] * way.x + piece[1] * way.y, way.z); };
        const auto within = [&]() __attribute__((always_inline)) {
            return with<&Field_site::point, &Field_site::dx, &Field_site::dy>(at, turned(at.point) + float3(piece[2], 0.0F), turned(at.dx), turned(at.dy));
        };
        return basis == field_basis_piece ? within() : textures.placed(at, basis);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KEYS]

inline auto imaging_key::level(const float4 lanes) const -> float {
    const float4 color = straight_color(lanes, alpha);
    const bool seen = !metal::any(metal::isnan(color)) && (color.a > 0.0F || measure == imaging_measure_coverage);
    const float value = seen ? measured(measure, light, color) : NAN;
    return present(stops != 0U ? light_stops(value) : value, !metal::isnan(value));
}

inline auto imaging_key::answered(const float value, const float edge) const -> float {
    const auto window = [&] {
        const bool2 bounded = metal::isfinite(float2(low, high));
        const bool turned = circular(measure) && metal::all(bounded);
        const float radius = 0.5F * metal::fract(high - low);
        const float offset = value - metal::fract(low) - radius;
        const float2 inside = turned ? float2(radius - metal::abs(offset - metal::rint(offset)), INFINITY) : metal::select(float2(INFINITY), float2(value - low, high - value), bounded);
        const bool open = turned && high - low >= 1.0F;
        return open ? 1.0F : smootherstep(-edge, edge, inside.x) * smootherstep(-edge, edge, inside.y);
    };
    const auto held = [&]() -> float {
        switch (answer) {
        case imaging_key_answer_window:
            return window();
        case imaging_key_answer_outside:
            return 1.0F - window();
        case imaging_key_answer_value:
            return metal::saturate(value);
        }
    };
    return metal::isnan(value) ? 0.0F : held();
}

template <typename Read>
[[gnu::always_inline]] inline auto imaging_key::operator()(const Field_site, const Read read) const -> Field_sample {
    constexpr uint sides = 2U;
    constexpr uint directions = sides + 4U;
    const Field_sample held = read.before(source);
    const float4 lost = metal::sqrt(held.variance);
    const bool varies = metal::any(held.slope[0] != 0.0F) || metal::any(held.slope[1] != 0.0F) || metal::any(lost != 0.0F);
    const float3 spread = fold(Steps<directions>(varies ? directions : 0U), float3(0.0F), [&](const uint index, const float3 sum) {
        const float4 step = index < sides ? held.slope[int(index)] : metal::select(float4(0.0F), lost, uint4(0U, 1U, 2U, 3U) == index - sides);
        const float apart = level(held.value + 0.5F * step) - level(held.value - 0.5F * step);
        const float nearest = circular(measure) ? apart - metal::rint(apart) : apart;
        const float change = metal::isfinite(nearest) ? nearest : 0.0F;
        return sum + (index < sides ? change * float3(index == 0U, index == 1U, 0.0F) : float3(0.0F, 0.0F, change * change));
    });
    const float value = level(held.value);
    const float edge = metal::sqrt(softness * softness + 0.25F * metal::length_squared(spread.xy) + 3.0F * spread.z);
    const auto across = [&](const float step) { return step != 0.0F ? answered(value + 0.5F * step, edge) - answered(value - 0.5F * step, edge) : 0.0F; };
    const float hidden = across(metal::sqrt(spread.z));
    return Dual<2>(answered(value, edge), float2(across(spread.x), across(spread.y)), metal::float2x2(0.0F), hidden * hidden);
}

// --- [CANVAS]

inline auto imaging_canvas::lengths(const float2 pixels) const -> float2 { return metal::any(float2(extent) <= 0.0F) ? pixels : float2(extent); }

[[gnu::always_inline]] inline auto imaging_canvas::site(const float2 at, const float2 pixels) const -> Field_site {
    const float2 pitch = lengths(pixels) / pixels;
    return Field_site(Surface_location{float3(at * pitch, 0.0F), float3(pitch.x, 0.0F, 0.0F), float3(0.0F, pitch.y, 0.0F)}, time, shutter);
}

// --- [SELECTIONS]

template <typename Host>
[[gnu::always_inline]] static inline auto selected(const device uchar* const chain, const Field_site at, const Host host) -> float {
    const Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER), imaging_key> types{};
    return reinterpret_cast<const device field_chain_header*>(chain)->steps != 0U ? metal::saturate(fields_sampled<1U>(chain, types, at, host)[0U].value.x) : 1.0F;
}

#endif
