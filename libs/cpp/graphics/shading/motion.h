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
    float span MEANING("Seconds a stored value covers, 1 for a velocity a second. Below 0 where it leads back in time");
    float moment MEANING("Seconds from the picture that reads it to the one its vectors stand on. 0 for the same picture, below 0 for an earlier one");
    uint32_t confident MEANING("1 where the third lane holds confidence from 0 to 1, below 0 all over past a cut, and the fourth the meters a surface moves away. 0 to trust every finite vector");
    picture_fit fit MEANING("How it lies on a picture of another shape. Nothing outside it moves");
} motion_field;

static_assert(sizeof(motion_field) == 32U && alignof(motion_field) == 4U);
static_assert(__builtin_offsetof(motion_field, span) == 16U && __builtin_offsetof(motion_field, fit) == 28U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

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

    auto cut(const float2 at) const -> bool { return field.confident != 0U && !metal::is_null_texture(picture) && picture.sample(flow_nearest, metal::fma(scale, at, origin)).z < 0.0F; }

    auto velocity(const float2 at) const -> Motion {
        const auto read = [&] {
            const float2 texel = metal::fma(scale, at, origin);
            const float4 stored = picture.sample(flow_linear, texel);
            const float2 moved = (stored.x * float2(field.across) + stored.y * float2(field.down)) / (field.span * scale);
            const float2 surface = field.confident != 0U ? float2(metal::saturate(stored.z), stored.w / field.span) : float2(1.0F, 0.0F);
            return present(float4(moved, surface)) && inside_extent(texel, texture_extent(picture)) ? Motion{moved, surface.x, surface.y} : Motion{float2(0.0F), 0.0F, 0.0F};
        };
        return metal::is_null_texture(picture) ? Motion{float2(0.0F), 1.0F, 0.0F} : read();
    }

    auto operator()(const float2 at, const float seconds, const float when = 0.0F) const -> Motion {
        constexpr uint refinements = 4U;
        const float lead = field.moment - when;
        const float2 stood = fold(Steps<refinements>(lead == 0.0F ? 0U : refinements), at, [&](const uint, const float2 held) { return at + lead * velocity(held).offset; });
        const Motion found = velocity(stood);
        const float missed = metal::distance(at + lead * found.offset, stood);
        return {seconds * found.offset, found.confidence * (1.0F - metal::smoothstep(0.5F, 1.5F, missed)), seconds * found.recession};
    }
};

}
#endif
