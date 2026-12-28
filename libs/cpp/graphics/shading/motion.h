#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "primitives.h"
#include "textures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct shading_motion_field {
    packed_float2 across PARAMETER(parameter_unit_pixel, -INFINITY, INFINITY, "Texels of its own picture, right and down, that a unit of the first lane moves a point");
    packed_float2 down PARAMETER(parameter_unit_pixel, -INFINITY, INFINITY, "Texels of its own picture, right and down, that a unit of the second lane moves a point");
    float span PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Seconds of its clip a stored value covers, 1 for a velocity a second. Below 0 where it leads back in time");
    float moment PARAMETER(
        parameter_unit_second, -INFINITY, INFINITY, "Seconds of its clip from the picture that reads it to the one its vectors stand on. 0 for the same picture, below 0 for an earlier one");
    uint32_t confident MEANING("1 where the third lane holds confidence from 0 to 1, below 0 all over where the two pictures its vectors join are two shots, and the fourth the meters a surface moves "
                               "away. 0 to trust "
                               "every finite vector");
    shading_picture_fit fit MEANING("How it lies on a picture of another shape. Nothing outside it moves");
} shading_motion_field;

static_assert(sizeof(shading_motion_field) == 32U && alignof(shading_motion_field) == 4U);
static_assert(__builtin_offsetof(shading_motion_field, span) == 16U && __builtin_offsetof(shading_motion_field, fit) == 28U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET(shading_motion_field, frame) = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .moment = 0.0F, .confident = 1U, .fit = shading_picture_fit_stretched};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCES]

MEANING("Displacements in pixels with their confidence, as optical flow and a renderer write them, to the place each point has some seconds away. Below 0 they lead to an earlier "
        "picture") static inline shading_motion_field
shading_motion_field_displacement(const float seconds) {
    const shading_motion_field field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = seconds, .moment = 0.0F, .confident = 1U, .fit = shading_picture_fit_stretched};
    return field;
}

MEANING("Velocities in meters a second, right and up, on texels that lie so many meters apart across and down, as a fluid writes them") static inline shading_motion_field
shading_motion_field_velocity(const packed_float2 spacing) {
    const shading_motion_field field = {.across = {1.0F / spacing.x, 0.0F}, .down = {0.0F, -1.0F / spacing.y}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = shading_picture_fit_stretched};
    return field;
}

MEANING("Displacements in clip space, right and up over a picture of so many texels, as an engine writes them") static inline shading_motion_field shading_motion_field_clip_space(
    const packed_float2 texels, const float seconds) {
    const shading_motion_field field = {.across = {0.5F * texels.x, 0.0F}, .down = {0.0F, -0.5F * texels.y}, .span = seconds, .moment = 0.0F, .confident = 0U, .fit = shading_picture_fit_stretched};
    return field;
}

#ifdef __METAL_VERSION__
namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Motion {
    float2 offset;
    float confidence;
    float recession;
};

struct Motion_reader {
    metal::texture2d<float> picture;
    shading_motion_field field;
    float2 scale;
    float2 origin;

    MEANING("Reader of a picture of so many texels, which can stand apart from it as numbers") static auto over(
        const metal::texture2d<float> picture, const shading_motion_field field, const float2 extent, const float2 size) -> Motion_reader {
        const float2 scale = float2(shading_picture_fitted_scale(field.fit, packed_float2(extent), packed_float2(size))) * size / extent;
        return {picture, field, scale, 0.5F * (size - scale * extent)};
    }

    static auto over(const metal::texture2d<float> picture, const shading_motion_field field, const float2 extent) -> Motion_reader {
        return over(picture, field, extent, metal::is_null_texture(picture) ? extent : float2(texture_extent(picture)));
    }

    auto cut(const float2 at, const float seconds) const -> bool {
        const float later = field.moment + metal::max(field.span, 0.0F) - 0x1p-10F * metal::abs(seconds);
        const bool passed = (later <= 0.0F) != (later <= seconds);
        return passed && field.confident != 0U && !metal::is_null_texture(picture) && picture.sample(edge_texels, metal::fma(scale, at, origin)).z < 0.0F;
    }

    auto trust(const float4 stored) const -> float { return field.confident != 0U ? (present(stored) ? metal::saturate(stored.z) : 0.0F) : float(present(stored.xy)); }

    auto moved(const float3 stored, const float confidence) const -> Motion {
        const float2 offset = (stored.x * float2(field.across) + stored.y * float2(field.down)) / (field.span * scale);
        return {offset, confidence, field.confident != 0U ? stored.z / field.span : 0.0F};
    }

    MEANING("Velocity from the four texels around a place, each by its trust, in any picture that hands out its texels") template <typename Picture>
    auto weighed(const Picture texels, const float2 at) const -> Motion {
        const float2 place = metal::fma(scale, at, origin);
        const auto summed = [&] {
            const float2 corner = metal::floor(place - 0.5F);
            const float2 share = place - 0.5F - corner;
            const int2 last = int2(texture_extent(texels)) - 1;
            const float4 sums = fold(Steps<4U>(), float4(0.0F), [&](const uint tap, const float4 held) {
                const int2 step(int(tap & 1U), int(tap >> 1U));
                const float4 stored = texels.read(uint2(metal::clamp(int2(corner) + step, int2(0), last)));
                const float2 part = metal::mix(1.0F - share, share, float2(step));
                const float weight = part.x * part.y * trust(stored);
                return weight > 0.0F ? held + weight * float4(stored.xyw, 1.0F) : held;
            });
            return sums.w > 0.0F ? moved(sums.xyz / sums.w, sums.w) : Motion{};
        };
        return inside_extent(place, texture_extent(texels)) ? summed() : Motion{};
    }

    auto velocity(const float2 at) const -> Motion {
        const float2 place = metal::fma(scale, at, origin);
        const auto read = [&] {
            const float4 stored = picture.sample(edge_linear, place);
            return trust(stored) == 1.0F ? moved(stored.xyw, 1.0F) : weighed(picture, at);
        };
        return metal::is_null_texture(picture) ? Motion{float2(0.0F), 1.0F, 0.0F} : inside_extent(place, texture_extent(picture)) ? read() : Motion{};
    }

    MEANING("Motion of a point, followed from where its vector stands. It loses confidence where no vector leads there") template <typename Moving>
    auto followed(const Moving moving, const float2 at, const float seconds, const float when = 0.0F) const -> Motion {
        struct Stand {
            Motion found;
            float2 place;
            float missed;
        };

        const float lead = field.moment - when;
        const auto stood = [&](const float2 place) {
            const Motion found = moving(place);
            return Stand{found, place, metal::length(scale * (at + lead * found.offset - place))};
        };
        const auto [found, place, missed] =
            fold(Steps<4U>(), stood(at), [&](const uint, const Stand held) { return stood(at + lead * held.found.offset); }, [](const Stand held) { return held.missed > 0x1p-6F; });
        return {seconds * found.offset, found.confidence * (1.0F - metal::smoothstep(0.5F, 1.5F, missed)), seconds * found.recession};
    }

    auto operator()(const float2 at, const float seconds, const float when = 0.0F) const -> Motion {
        return followed([&](const float2 place) { return velocity(place); }, at, seconds, when);
    }
};

}
#endif
