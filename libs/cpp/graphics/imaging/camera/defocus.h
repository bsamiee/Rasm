#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "lens.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { defocus_reach_limit = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) imaging_defocus_role : uint32_t {
    imaging_defocus_role_scene MEANING("Linear light, premultiplied"),
    imaging_defocus_role_depth MEANING("Meters along the view to what each place shows, in red. 1e9 and more is as far as light comes from, 0 is unknown and stays sharp"),
    imaging_defocus_role_radius MEANING("Radius of the blur in pixels, in red, below 0 in front of the focus. Made from the depth and the fields, or measured elsewhere and supplied"),
    imaging_defocus_role_share MEANING(
        "Share of the blur at each place, from 0 to 1 in red. All of it where absent. It scales the radius wherever that comes from, and light keeps the share of the place it leaves"),
    imaging_defocus_role_aperture MEANING("Picture hung in the opening, by which light passes"),
    imaging_defocus_role_opening MEANING("Light each point of the opening passes, 1 on average"),
    imaging_defocus_role_behind MEANING("Picture this operation made of what the scene hides. The alpha of the scene is then the share of a pixel it holds"),
    imaging_defocus_role_grain MEANING("Light added after the blur, so that grain taken off the scene before it stays whole"),
    imaging_defocus_role_picture MEANING("The finished picture"),
    imaging_defocus_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} imaging_defocus_role;

typedef struct imaging_defocus {
    Lens lens;
    Lens_glass glass MEANING("What the glass takes from the light on its way through the opening");
    packed_float2 zone PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distances before and behind the focus that stay sharp, past which the blur grows as it does from the focus") USUAL(0.0F, 1.0F);
    packed_float2 strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factors on the blur in front of the focus and behind it") USUAL(0.0F, 2.0F);
    packed_float4 channel_scale PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Factors on the blur of red, green, blue and alpha");
    float radius PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Blur as a share of the height of the picture, below 0 as in front of the focus, read where neither depth nor radii are given");
    float limit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Widest blur as a share of the height of the picture") USUAL(0.005F, 0.1F);
    float highlights PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Stops by which clipped white was brighter than the picture holds") USUAL(0.0F, 4.0F);
    float detail PARAMETER(parameter_unit_one, 4.0F, 64.0F, "Texels from the middle of a blur to its rim that every size of blur is resolved with") USUAL(6.0F, 16.0F);
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of this picture, which the fields read");
    metal_wrap_mode_code border;
} imaging_defocus;

typedef struct imaging_defocus_level {
    float texels MEANING("Texels of the level across a pixel of the picture");
    float limit MEANING("Widest radius in pixels of the picture");
    float side MEANING("-1 for light in front of the focus, 1 for light behind it");
    float hidden MEANING("Weight by which the nearest light behind the focus stands in for what an edge hides, 0 where nothing is hidden or a picture states it");
    float level;
    float last;
    uint32_t layered MEANING("1 where the alpha of the scene is the share of a pixel it holds");
    uint32_t reserved;
} imaging_defocus_level;

typedef struct imaging_defocus_view {
    float radius MEANING("Blur in points, below 0 in front of the focus");
    float widest MEANING("Largest size the radius reaches anywhere on the layer");
    Lens_pupil pupil;
    float highlights PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Stops by which clipped white was brighter than the layer holds") USUAL(0.0F, 4.0F);
    float scale MEANING("Points in one unit of length, 0 where lengths are shares of the short side");
} imaging_defocus_view;

typedef struct imaging_defocus_shapes {
    Lens_pupil pupil;
    Lens_glass glass;
    packed_float4 channel_scale PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Factors on the blur of red, green, blue and alpha");
    packed_float2 radii MEANING("Blur in pixels in the first row and in the last, below 0 in front of the focus");
    packed_float2 first MEANING("Place in the picture of the first column, 0 where the axis of the glass meets it and 1 half a diagonal away");
    packed_float2 last MEANING("Place in the picture of the last column");
    uint32_t columns;
    uint32_t rows;
} imaging_defocus_shapes;

typedef struct Defocus_radius {
    metal_varying_parameters scale MEANING("Factor on the blur of the lens");
    Lens lens;
    packed_float2 zone PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distances before and behind the focus that stay sharp, past which the blur grows as it does from the focus");
    packed_float2 strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factors on the blur in front of the focus and behind it") USUAL(0.0F, 2.0F);
    float limit MEANING("Widest radius in pixels");
#ifdef __METAL_VERSION__
    auto operator()(float inverse, float2 uv, float height, float factor) const -> float;
#endif
} Defocus_radius;

typedef struct Defocus_gather {
    Lens_pupil pupil;
    packed_float4 channel_scale MEANING("Blur of red, green, blue and alpha over the radius, as a lens focuses each color at its own distance");
    float limit MEANING("Widest radius in pixels");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Stops of weight white light gains over black, which stands in for clipped highlights");
    metal_table_texture depth;
    metal_wrap_mode_code border;
    uint32_t reserved;
} Defocus_gather;

static_assert(sizeof(imaging_defocus) == 284U && alignof(imaging_defocus) == 4U);
static_assert(sizeof(imaging_defocus_level) == 32U && alignof(imaging_defocus_level) == 4U);
static_assert(sizeof(imaging_defocus_view) == 76U && alignof(imaging_defocus_view) == 4U);
static_assert(sizeof(imaging_defocus_shapes) == 144U && alignof(imaging_defocus_shapes) == 4U && __builtin_offsetof(imaging_defocus_shapes, channel_scale) == 96U
              && __builtin_offsetof(imaging_defocus_shapes, columns) == 136U);
static_assert(__builtin_offsetof(imaging_defocus, glass) == 192U && __builtin_offsetof(imaging_defocus, zone) == 228U && __builtin_offsetof(imaging_defocus, radius) == 260U);
static_assert(sizeof(Defocus_radius) == 232U && alignof(Defocus_radius) == 8U);
static_assert(sizeof(Defocus_gather) == 104U && alignof(Defocus_gather) == 8U);
static_assert(__builtin_offsetof(Defocus_radius, lens) == 16U && __builtin_offsetof(Defocus_radius, zone) == 208U && __builtin_offsetof(Defocus_radius, limit) == 224U);
static_assert(__builtin_offsetof(Defocus_gather, channel_scale) == 60U && __builtin_offsetof(Defocus_gather, depth) == 88U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELS]

static inline float imaging_defocus_octave(const float reach, const float detail, const float last) {
    const float ratio = 2.0F * reach / detail;
    const float octave = ratio > 1.0F ? __builtin_log2f(ratio) : 0.0F;
    const float whole = __builtin_floorf(octave);
    const float turn = 3.0F * (octave - whole) - 1.0F;
    const float settled = whole + (turn < 0.0F ? 0.0F : turn < 1.0F ? turn : 1.0F);
    return settled < last ? settled : last;
}

static inline float imaging_defocus_held(const float octave, const float level, const float hidden) {
    const float held = octave - level + 1.0F;
    return held < hidden ? hidden : held < 1.0F ? held : 1.0F;
}

static inline float imaging_defocus_passed(const float octave, const float level, const float hidden) {
    const float held = imaging_defocus_held(octave, level, hidden);
    return held > 0.0F ? imaging_defocus_held(octave, level + 1.0F, hidden) / held : 0.0F;
}

#ifdef __METAL_VERSION__

// --- [RADIUS]

[[gnu::always_inline]] static inline auto lens_blur(const Lens lens, const float2 zone, const float2 strength, const float inverse, const float2 uv) -> float {
    const float sharp = lens.sharp(uv * extent_of(lens.projection));
    const float2 kept = zone * sharp;
    const float nearer = kept.x < 1.0F ? sharp / (1.0F - kept.x) : INFINITY;
    const float farther = sharp / (1.0F + kept.y);
    const float apart = inverse < farther ? farther - inverse : inverse > nearer ? nearer - inverse : 0.0F;
    return lens_spread(lens.focus) * (apart < 0.0F ? strength.x : strength.y) * apart;
}

inline auto Defocus_radius::operator()(const float inverse, const float2 uv, const float height, const float factor) const -> float {
    const float radius = factor * height * lens_blur(lens, float2(zone), float2(strength), inverse, uv);
    return present(radius) ? metal::clamp(radius, -limit, limit) : 0.0F;
}

// --- [HIGHLIGHTS]

static inline auto highlights_raised(const float4 color, const float stops) -> float4 {
    const float peak = safe_div(metal::max3(color.r, color.g, color.b), color.a);
    return float4(color.rgb / (1.0F - (1.0F - metal::exp2(-stops)) * metal::saturate(peak)), color.a);
}

static inline auto highlights_lowered(const float4 color, const float stops) -> float4 {
    const float peak = safe_div(metal::max3(color.r, color.g, color.b), color.a);
    return float4(color.rgb / (1.0F + (1.0F - metal::exp2(-stops)) * metal::clamp(peak, 0.0F, metal::exp2(stops))), color.a);
}

// --- [OCCLUSION]

struct Pupil_light {
    float4 light;
    float4 share;

    auto operator+(const Pupil_light other) const -> Pupil_light { return {light + other.light, share + other.share}; }

    auto within(const float4 taken) const -> Pupil_light {
        constexpr float rounding = 1.0F + 0x1p-6F;
        const float4 room = metal::saturate(safe_div(1.0F - rounding * taken, share));
        return {room * light, room * share};
    }

    auto over(const Pupil_light behind) const -> Pupil_light { return *this + behind.within(share); }

    auto filling() const -> Pupil_light { return {safe_div(light, share), float4(share > 0.0F)}; }
};

// --- [VIEWS]

template <typename Tap, typename Radius>
[[gnu::always_inline]] static inline auto defocused(
    const imaging_defocus_view view, const float2 position, const float4 bounds, const float pixel, const uint reads, const Tap tap, const Radius radius_at) -> float4 {
    constexpr uint most_reads = 256U;
    const float4 center = tap(position);
    const float own = radius_at(position);
    const float widest = metal::abs(view.widest) * lens_reach(view.pupil);
    const float texels = M_PI_F * widest * widest / (pixel * pixel);
    const Steps<most_reads> steps(metal::min(metal::ceil(texels), float(reads)));
    const auto gathered = [&]() __attribute__((always_inline)) {
        const auto opening = lens_opening(view.pupil, field_offset(position - bounds.xy - 0.5F * bounds.zw, bounds.zw));
        const float each_read = texels / float(steps.count);

        struct Sides {
            Pupil_light front;
            Pupil_light back;
        };

        const Pupil_light none{float4(0.0F), float4(0.0F)};
        const Sides sides = fold(steps, Sides{none, none}, [&](const uint index, const Sides held) {
            const float2 offset = widest * fibonacci_point(index, steps.count).disc();
            const float radius = radius_at(position + offset);
            const float carried = radius < 0.0F ? -radius : own < 0.0F ? -own : metal::min(radius, own);
            const float4 share = carried > 0.0F ? each_read * opening(-offset / pixel, float4(carried / pixel), radius < 0.0F ? -1.0F : 1.0F) : float4(0.0F);
            const auto arrived = [&] { return Pupil_light{share * highlights_raised(tap(position + offset), view.highlights), share}; };
            return !metal::any(share > 0.0F) ? held : radius < 0.0F ? Sides{held.front + arrived(), held.back} : Sides{held.front, held.back + arrived()};
        });
        const Pupil_light whole = sides.front.over((sides.back.over({highlights_raised(center, view.highlights) * 0x1p-10F, float4(0x1p-10F)})).filling());
        return highlights_lowered(safe_div(whole.light, whole.share), view.highlights);
    };
    return texels > 1.0F ? gathered() : center;
}
#endif

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PLANS]

typedef struct imaging_defocus_shot {
    const void* _Nullable fields MEANING(
        "Chain of the fields that its lens, zone, strength and radius follow at each pixel, as field_graph_lower writes it for the record below. Their points lie in pixels");
    imaging_defocus defocus;
} imaging_defocus_shot;

[[gnu::nothrow]] MEANING("Passes that blur a scene as its lens would. They start from a depth, from radii, from fields, or from one radius for the whole picture") size_t
    imaging_defocus_plan(const imaging_defocus_shot* shot, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that draw the shape a point takes for each depth down the picture and each place across it. The light of a shape adds up to the share the barrel lets through, and "
                         "one alone is the spread of a convolution. "
                         "Reads the aperture and gives the picture among the roles of a defocus") size_t
    imaging_defocus_shapes_plan(const imaging_defocus_shapes* shapes, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
