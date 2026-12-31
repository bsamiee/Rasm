#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_defocus_detail_limit MEMBER(imaging_defocus, detail_limit) = 64, imaging_defocus_level_limit = 12, imaging_defocus_tile = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) imaging_defocus_role : uint32_t {
    imaging_defocus_role_scene MEANING("Linear light, premultiplied"),
    imaging_defocus_role_depth MEANING("Meters along the view to what each place shows, in red. 1e9 and more is as far as light comes from, 0 is unknown and stays sharp"),
    imaging_defocus_role_radius MEANING("Radius of the blur in pixels, in red, below 0 in front of the focus. Made from the depth and the fields, or measured elsewhere and supplied"),
    imaging_defocus_role_share
    MEANING("Share of the blur at each place, from 0 to 1 in red. All of it where absent. It scales the radius wherever that comes from, and light keeps the share of the place it leaves"),
    imaging_defocus_role_aperture MEANING("Picture hung in the opening, by which light passes"),
    imaging_defocus_role_opening MEANING("Light each point of the opening passes, 1 on average"),
    imaging_defocus_role_behind MEANING("Picture this operation made of what the scene hides. The alpha of the scene is then the share of a pixel it holds"),
    imaging_defocus_role_grain MEANING("Light added after the blur, so that grain taken off the scene before it stays whole"),
    imaging_defocus_role_picture MEANING("The finished picture"),
    imaging_defocus_role_shapes
    MEANING("Shapes a point takes, by depth down the sheet and by place in the picture across it. The light of a shape adds up to the share the barrel lets through, and one "
            "alone is the spread of a convolution"),
    imaging_defocus_role_front
    MEANING("Light in front of the focus that spreads wider than a halved picture resolves, at that size. Made part by part and held over the whole picture, it leaves a window what is near to it"),
    imaging_defocus_role_front_radius MEANING("Radius of that light in pixels, below 0, and in green the share of a texel it fills"),
    imaging_defocus_role_back MEANING("The same light from behind the focus"),
    imaging_defocus_role_back_radius MEANING("Its radius, above 0, and share"),
    imaging_defocus_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} imaging_defocus_role;

typedef struct imaging_defocus {
    imaging_lens lens;
    packed_float2 zone PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distances before and behind the focus that stay sharp, past which the blur grows as it does from the focus") USUAL(0.0F, 1.0F);
    packed_float2 strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factors on the blur in front of the focus and behind it") USUAL(0.0F, 2.0F);
    packed_float4 channel_scale PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Factors on the blur of red, green, blue and alpha");
    float radius PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Blur as a share of the height of the picture, below 0 as in front of the focus, read where neither depth nor radii are given");
    float limit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Widest blur as a share of the height of the picture") USUAL(0.005F, 0.1F);
    float highlights PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Stops by which clipped white was brighter than the picture holds") USUAL(0.0F, 4.0F);
    float detail PARAMETER(parameter_unit_one, 4.0F, imaging_defocus_detail_limit, "Most texels from the middle of a blur to its rim. Every size of blur gets at least half of them")
        USUAL(5.0F, 12.0F);
    float highlight_detail PARAMETER(parameter_unit_one,
        0.0F,
        imaging_defocus_detail_limit,
        "The same for a light so bright that its blur shows by itself, as blades, rings and dust need more than an even area. Below the other it changes nothing") USUAL(16.0F, 64.0F);
    float time SUPPLIED("Seconds at which the fields are read");
    shading_texture_wrap border MEANING("What lies beyond the sides of the picture");
} imaging_defocus;

typedef struct imaging_defocus_level {
    float texels MEANING("Texels of the level across a pixel of the picture");
    float limit MEANING("Widest radius in pixels of the picture");
    float spread MEANING("Farthest the opening reaches in any color, over the radius");
    float radius MEANING("Radius in pixels where no picture states one");
    float side MEANING("-1 for light in front of the focus, 1 for light behind it");
    float hidden MEANING("Weight by which the nearest light behind the focus stands in for what an edge hides, 0 where nothing is hidden or a picture states it");
    float level;
    float last;
    uint32_t layered MEANING("1 where the alpha of the scene is the share of a pixel it holds");
    uint32_t standing MEANING("First level that stands whole beside a window, past the last where none does");
    shading_kernel_origin origin MEANING("First pixel of the window in the whole picture");
    shading_kernel_origin whole MEANING("Pixels of the whole picture");

#ifdef __METAL_VERSION__
    auto extent(const uint at) const -> float2 { return float2((uint2(whole.x, whole.y) + (1U << at) - 1U) >> at); }

    auto first(const uint at) const -> float2 { return at < standing ? float2(uint2(origin.x, origin.y) >> at) : float2(0.0F); }

    auto place(const uint2 position) const -> float2 { return (first(uint(level)) + graphics::shading::sample_position(position)) / extent(uint(level)); }

    auto texel(const float2 uv, const uint at) const -> float2 { return uv * extent(at) - first(at); }
#endif
} imaging_defocus_level;

typedef struct imaging_defocus_shapes {
    packed_float2 radii MEANING("Blur in pixels in the first row and in the last, below 0 in front of the focus");
    packed_float2 first MEANING("Place in the picture of the first column, 0 where the axis of the glass meets it and 1 half a diagonal away");
    packed_float2 last MEANING("Place in the picture of the last column");
    uint32_t columns;
    uint32_t rows;
} imaging_defocus_shapes;

static_assert(sizeof(imaging_defocus) == sizeof(imaging_lens) + 60U && alignof(imaging_defocus) == 4U && __builtin_offsetof(imaging_defocus, radius) == sizeof(imaging_lens) + 32U);
static_assert(sizeof(imaging_defocus_level) == 56U && alignof(imaging_defocus_level) == 4U && __builtin_offsetof(imaging_defocus_level, origin) == 40U);
static_assert(sizeof(imaging_defocus_shapes) == 32U && alignof(imaging_defocus_shapes) == 4U && __builtin_offsetof(imaging_defocus_shapes, columns) == 24U);

#ifndef __METAL_VERSION__

typedef struct imaging_defocus_shot {
    const void* _Nullable fields
        MEANING("Chain of the fields that its lens, zone, strength and radius follow at each pixel, as field_graph_lower writes it for the record below. Their points lie in pixels");
    imaging_defocus defocus;
    imaging_defocus_shapes shapes MEANING("What the sheet of shapes holds, read where that is wanted");
    uint32_t halvings SUPPLIED("Times the whole picture was halved to the light that spreads far, 0 where a window gathers that light from around itself");
    shading_kernel_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it. The pictures of the fields lie over the whole, all others over the part");
    shading_kernel_origin whole SUPPLIED(
        "Pixels of the whole picture. The projection and the sensor of the lens, the radius and the limit are then those of the whole. 0 where the picture is all of it");
} imaging_defocus_shot;

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Farthest the opening reaches in any color, over the radius of the blur") static inline float imaging_defocus_spread(const imaging_lens_pupil pupil, const packed_float4 channel_scale) {
    const float warm = channel_scale.x > channel_scale.y ? channel_scale.x : channel_scale.y;
    const float cold = channel_scale.z > channel_scale.w ? channel_scale.z : channel_scale.w;
    return imaging_lens_reach(pupil) * (warm > cold ? warm : cold);
}

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]]
MEANING("Passes that blur a scene as its lens would, from a depth, from radii, from fields, or from one radius for the whole picture, or that draw a sheet of the shapes its points take")
size_t imaging_defocus_plan(const imaging_defocus_shot* shot, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RADIUS]

static inline auto lens_blur(const thread imaging_defocus& defocus, const float depth, const float2 uv) -> float {
    const float inverse = inverse_distance(depth);
    const float sharp = defocus.lens.sharp(uv * extent_of(defocus.lens.projection));
    const float2 kept = float2(defocus.zone) * sharp;
    const float nearer = kept.x < 1.0F ? sharp / (1.0F - kept.x) : INFINITY;
    const float farther = sharp / (1.0F + kept.y);
    const float apart = inverse < farther ? farther - inverse : inverse > nearer ? nearer - inverse : 0.0F;
    return imaging_lens_spread(defocus.lens.focus) * (apart < 0.0F ? defocus.strength.x : defocus.strength.y) * apart;
}

// --- [VIEWS]

template <typename Tap, typename Radius>
[[gnu::always_inline]] static inline auto defocused(
    const thread imaging_defocus& defocus, const float2 position, const float4 bounds, const float pixel, const uint reads, const float turn, const bool even, const Tap tap, const Radius radius_at)
    -> float4 {
    constexpr uint most_reads = 256U;
    const imaging_lens_pupil pupil = defocus.lens.pupil;
    const float4 scale(defocus.channel_scale);
    const float4 center = tap(position);
    const float own = radius_at(position);
    const float widest = bounds.w * defocus.limit * imaging_defocus_spread(pupil, defocus.channel_scale);
    const float texels = M_PI_F * widest * widest / (pixel * pixel);
    const Steps<most_reads> steps(metal::min(metal::ceil(texels), float(reads)));
    const auto gathered = [&]() {
        const auto opening = lens_opening(pupil, defocus.lens.field(position - bounds.xy, bounds.zw));
        const float each_read = texels / float(steps.count);

        struct Sides {
            Pupil_light front;
            Pupil_light back;
        };

        const Pupil_light none{float4(0.0F), float4(0.0F)};
        const Sides sides = fold(steps, Sides{none, none}, [&](const uint index, const Sides held) {
            const Sample_point point = fibonacci_point(index, steps.count, float2(turn, 0.5F));
            const float2 offset = widest * (even ? point.disc() : point.around(point.scalar()));
            const float covered = even ? each_read : 2.0F * point.scalar() * each_read;
            const float radius = radius_at(position + offset);
            const float carried = radius < 0.0F ? -radius : own < 0.0F ? -own : metal::min(radius, own);
            const float4 share = carried > 0.0F ? covered * opening(-offset / pixel, scale * (carried / pixel), radius < 0.0F ? -1.0F : 1.0F) : float4(0.0F);
            const auto arrived = [&] { return Pupil_light{share * highlights_raised(tap(position + offset), defocus.highlights), share}; };
            return !metal::any(share > 0.0F) ? held : radius < 0.0F ? Sides{held.front + arrived(), held.back} : Sides{held.front, held.back + arrived()};
        });
        const Pupil_light whole = sides.front.over((sides.back.over({highlights_raised(center, defocus.highlights) * 0x1p-10F, float4(0x1p-10F)})).filling());
        return highlights_lowered(safe_div(whole.light, whole.share), defocus.highlights);
    };
    return texels > 1.0F ? gathered() : center;
}

#endif
