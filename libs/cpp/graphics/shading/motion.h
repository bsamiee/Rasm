#pragma once

#include "parameter.h"
#include "primitives.h"
#include "textures.h"
#ifdef __METAL_VERSION__
#include "geometry.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

constexpr metal::sampler flow_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler flow_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct motion_field {
    packed_float2 across MEANING("Texels of its own picture, right and down, that a unit of the first lane moves a point");
    packed_float2 down MEANING("Texels of its own picture, right and down, that a unit of the second lane moves a point");
    float span MEANING("Seconds of its clip a stored value covers, 1 for a velocity a second. Below 0 where it leads back in time");
    float moment MEANING("Seconds of its clip from the picture that reads it to the one its vectors stand on. 0 for the same picture, below 0 for an earlier one");
    uint32_t confident MEANING(
        "1 where the third lane holds confidence from 0 to 1, below 0 all over where the two pictures its vectors join are two shots, and the fourth the meters a surface moves away. 0 to trust "
        "every finite vector");
    picture_fit fit MEANING("How it lies on a picture of another shape. Nothing outside it moves");
} motion_field;

static_assert(sizeof(motion_field) == 32U && alignof(motion_field) == 4U);
static_assert(__builtin_offsetof(motion_field, span) == 16U && __builtin_offsetof(motion_field, fit) == 28U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCES]

MEANING("Displacements in pixels with their confidence, as optical flow and a renderer write them, to the place each point has some seconds away. Below 0 they lead to an earlier picture")

static inline motion_field motion_field_displacement(const float seconds) {
    const motion_field field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = seconds, .moment = 0.0F, .confident = 1U, .fit = picture_fit_stretched};
    return field;
}

MEANING("Velocities in meters a second, right and up, on texels that lie some meters apart, as a fluid writes them")

static inline motion_field motion_field_velocity(const float spacing) {
    const motion_field field = {.across = {1.0F / spacing, 0.0F}, .down = {0.0F, -1.0F / spacing}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
    return field;
}

MEANING("Displacements in clip space, right and up over a picture of so many texels, as an engine writes them")
static inline motion_field motion_field_clip_space(const packed_float2 texels, const float seconds) {
    const motion_field field = {.across = {0.5F * texels.x, 0.0F}, .down = {0.0F, -0.5F * texels.y}, .span = seconds, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
    return field;
}

#ifdef __METAL_VERSION__
namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Motion {
    float2 offset;
    float confidence;
    float recession;
};

struct Motion_reader {
    metal::texture2d<float> picture;
    motion_field field;
    float2 scale;
    float2 origin;

    static auto over(const metal::texture2d<float> picture, const motion_field field, const float2 extent) -> Motion_reader {
        const float2 size = metal::is_null_texture(picture) ? extent : float2(texture_extent(picture));
        const float2 scale = fitted_scale(field.fit, extent, size) * size / extent;
        return {picture, field, scale, 0.5F * (size - scale * extent)};
    }

    auto cut(const float2 at, const float seconds) const -> bool {
        const float later = field.moment + metal::max(field.span, 0.0F) - 0x1p-10F * metal::abs(seconds);
        const bool passed = (later <= 0.0F) != (later <= seconds);
        return passed && field.confident != 0U && !metal::is_null_texture(picture) && picture.sample(edge_texels, metal::fma(scale, at, origin)).z < 0.0F;
    }

    auto trust(const float4 stored) const -> float { return field.confident != 0U ? (present(stored) ? metal::saturate(stored.z) : 0.0F) : float(present(stored.xy)); }

    auto velocity(const float2 at) const -> Motion {
        const float2 place = metal::fma(scale, at, origin);
        const auto moved = [&](const float3 stored, const float confidence) {
            const float2 offset = (stored.x * float2(field.across) + stored.y * float2(field.down)) / (field.span * scale);
            return Motion{offset, confidence, field.confident != 0U ? stored.z / field.span : 0.0F};
        };
        const auto weighed = [&] {
            const float2 corner = metal::floor(place - 0.5F);
            const float2 share = place - 0.5F - corner;
            const float4 sums = fold(Steps<4U>(), float4(0.0F), [&](const uint tap, const float4 held) {
                const int2 step(int(tap & 1U), int(tap >> 1U));
                const float4 stored = picture.read(edge_texels, int2(corner), step);
                const float2 part = metal::mix(1.0F - share, share, float2(step));
                const float weight = part.x * part.y * trust(stored);
                return weight > 0.0F ? held + weight * float4(stored.xyw, 1.0F) : held;
            });
            return sums.w > 0.0F ? moved(sums.xyz / sums.w, sums.w) : Motion{float2(0.0F), 0.0F, 0.0F};
        };
        const auto read = [&] {
            const float4 stored = picture.sample(edge_linear, place);
            return trust(stored) == 1.0F ? moved(stored.xyw, 1.0F) : weighed();
        };
        return metal::is_null_texture(picture) ? Motion{float2(0.0F), 1.0F, 0.0F} : inside_extent(place, texture_extent(picture)) ? read() : Motion{float2(0.0F), 0.0F, 0.0F};
    }

    auto operator()(const float2 at, const float seconds, const float when = 0.0F) const -> Motion {
        struct Stand {
            Motion found;
            float2 place;
            float missed;
        };

        constexpr uint refinements = 4U;
        constexpr float settled = 0x1p-6F;
        const float lead = field.moment - when;
        const auto stood = [&](const float2 place) {
            const Motion found = velocity(place);
            return Stand{found, place, metal::length(scale * (at + lead * found.offset - place))};
        };
        const auto [found, place, missed] =
            fold(Steps<refinements>(), stood(at), [&](const uint, const Stand held) { return stood(at + lead * held.found.offset); }, [](const Stand held) { return held.missed > settled; });
        return {seconds * found.offset, found.confidence * (1.0F - metal::smoothstep(0.5F, 1.5F, missed)), seconds * found.recession};
    }
};

}
#endif
