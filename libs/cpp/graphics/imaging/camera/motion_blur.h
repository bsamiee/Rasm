#pragma once

#include "exposure.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_motion_blur_tap_limit = 256, imaging_motion_tile_limit = 64, imaging_motion_neighbor_limit = 32, imaging_motion_choice_limit = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_motion_blur {
    imaging_shutter shutter;
    motion_field motion MEANING("How the picture of motion states it. What the poses of the camera state is left out of it");
    shading_camera_depth depth MEANING("How the picture of depth stores it");
    packed_float2 light PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shares of the light at which this picture starts and stops standing for the scene. 0 and 1 where it stands for the whole exposure");
    float discontinuity PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distance between surfaces that hide one another") USUAL(0.05F, 2.0F);
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 100.0F, "Farthest a point is followed from its pictured place, at most 2,048 pixels") USUAL(0.02F, 0.5F);
    uint32_t taps PARAMETER(parameter_unit_one, 1, imaging_motion_blur_tap_limit, "Most moments of the exposure a pixel looks at") USUAL(16, 64);
    uint32_t poses MEANING("Places of the camera, spread evenly over the seconds this picture stands for. 0 for one that stands still, or whose motion the picture of motion holds");
    metal_seed_parameters seed MEANING("Noise between the moments. Its draw is the number of the frame");
} imaging_motion_blur;

typedef struct imaging_motion_tiles {
    packed_float2 span MEANING("First and last second a point is followed, from the moment of the picture");
    float reach MEANING("Farthest a point is followed, in pixels");
    uint32_t tile MEANING("Side of a tile in pixels");
    uint32_t width MEANING("Pixels of the picture");
    uint32_t height;
} imaging_motion_tiles;

static_assert(sizeof(imaging_motion_blur) == 108U && alignof(imaging_motion_blur) == 4U && sizeof(imaging_motion_tiles) == 24U && alignof(imaging_motion_tiles) == 4U);
static_assert(__builtin_offsetof(imaging_motion_blur, motion) == 24U && __builtin_offsetof(imaging_motion_blur, light) == 72U && __builtin_offsetof(imaging_motion_blur, seed) == 96U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline imaging_motion_tiles imaging_motion_tiled(const packed_float2 span, const float reach, const uint32_t width, const uint32_t height) {
    const float wanted = 0.125F * reach;
    const uint32_t tile = wanted <= 8.0F ? 8U : wanted < (float)imaging_motion_tile_limit ? (uint32_t)__builtin_ceilf(wanted) : imaging_motion_tile_limit;
    const float limit = (float)(imaging_motion_neighbor_limit * tile);
    const imaging_motion_tiles tiles = {.span = span, .reach = reach < limit ? reach : limit, .tile = tile, .width = width, .height = height};
    return tiles;
}

static inline imaging_motion_tiles imaging_motion_blur_tiles(const imaging_motion_blur blur, const uint32_t width, const uint32_t height) {
    const packed_float2 middle = {0.5F, 0.5F};
    const float across = 0.5F * (__builtin_fabsf(blur.shutter.readout.x) + __builtin_fabsf(blur.shutter.readout.y));
    const packed_float2 span = {imaging_shutter_moment(blur.shutter, blur.light.x, middle) - across, imaging_shutter_moment(blur.shutter, blur.light.y, middle) + across};
    return imaging_motion_tiled(span, blur.reach * (float)(width < height ? width : height), width, height);
}

#pragma clang diagnostic pop

#else

// --- [LIGHT]

struct Moved_light {
    float4 light;
    float share;
    float distance;

    auto over(const Moved_light other, const float discontinuity) const -> Moved_light {
#pragma METAL fp math_mode(safe)
        const bool hidden = distance - other.distance > discontinuity;
        const Moved_light front = hidden ? other : *this;
        const Moved_light back = hidden ? *this : other;
        const float rest = 1.0F - front.share;
        return {front.light + rest * back.light, front.share + rest * back.share, front.share > 0.5F ? front.distance : back.distance};
    }
};

// --- [DEPTH]

struct Flat_depth {
    auto operator()(const float2) const -> float { return 0.0F; }
};

struct Stored_depth {
    metal::texture2d<float, metal::access::read> picture;
    shading_camera_depth coding;

    auto operator()(const float2 at) const -> float { return metal::is_null_texture(picture) ? 0.0F : coding(clamped(picture, int2(at)).r); }
};

// --- [TRACES]

template <typename Depth>
struct Moving_picture {
    metal::texture2d<float> source;
    shading::Motion_reader motion;
    metal::texture2d<float, metal::access::read> choices;
    Depth depth;
    imaging_motion_tiles tiles;
    float discontinuity;

    struct Trace {
        float2 place;
        float2 miss;
        float2 step;
        float confidence;
    };

    auto velocity(const float2 at) const -> shading::Motion {
        const shading::Motion found = motion(at, 1.0F);
        const float farthest = metal::length(found.offset) * metal::max(-tiles.span.x, tiles.span.y);
        return {found.offset * metal::min(tiles.reach / metal::max(farthest, FLT_MIN), 1.0F), found.confidence, found.recession};
    }

    auto choice(const float2 at, const uint index) const -> float2 {
        const auto stored = [&] {
            const uint2 cells = texture_extent(choices) / uint2(1U, uint(imaging_motion_choice_limit) / 2U);
            const uint2 cell = metal::min(uint2(metal::max(at, 0.0F)) / tiles.tile, cells - 1U);
            const float4 pair = choices.read(cell + uint2(0U, cells.y * (index / 2U)));
            return (index & 1U) != 0U ? pair.zw : pair.xy;
        };
        return metal::is_null_texture(choices) ? float2(NAN) : stored();
    }

    auto longest(const float2 at, const float2 own) const -> float {
        const float speed =
            fold(Steps<uint(imaging_motion_choice_limit)>(), metal::length(own), [&](const uint index, const float held) { return metal::precise::fmax(held, metal::length(choice(at, index))); });
        return speed * (tiles.span.y - tiles.span.x);
    }

    [[gnu::always_inline]] auto landed(const float2 at, const float2 followed, const float when) const -> Moved_light {
#pragma METAL fp math_mode(safe)
        constexpr float settled = 0.25F;
        const auto refined = [&](const uint round, const Trace held) {
            const float2 place = held.place + held.step;
            const shading::Motion found = velocity(place);
            const float2 miss = at - when * found.offset - place;
            const float2 turn = miss - held.miss;
            const float2 secant = -(rotation(miss) * (held.step * rotation(turn))) / metal::length_squared(turn);
            return Trace{place, miss, round > 0U && metal::length(secant) < 4.0F * metal::length(miss) ? secant : miss, found.confidence};
        };
        const Trace trace = fold(Steps<3U>(), Trace{at, float2(INFINITY), -when * followed, 0.0F}, refined, [](const Trace held) { return metal::length(held.miss) > settled; });
        const float share = trace.confidence * (1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(trace.miss)));
        return share > 0.0F ? Moved_light{share * source.sample(edge_linear, trace.place), share, depth(trace.place)} : Moved_light{float4(0.0F), 0.0F, INFINITY};
    }

    [[gnu::always_inline]] auto seen(const float2 at, const float2 own, const float when) const -> Moved_light {
        constexpr float apart = 0.5F;
        return fold(Steps<uint(imaging_motion_choice_limit)>(), landed(at, own, when), [&](const uint index, const Moved_light held) {
            const float2 other = choice(at, index);
            return metal::distance(other, own) * metal::abs(when) > apart ? held.over(landed(at, other, when), discontinuity) : held;
        });
    }

    auto seen(const float2 at, const float when) const -> Moved_light { return seen(at, velocity(at).offset, when); }

    auto uncovered(const float2 at, const float2 own, const float when) const -> float4 {
#pragma METAL fp math_mode(safe)
        const float2 beside = at - when * own;
        return source.sample(edge_linear, depth(at) - depth(beside) > discontinuity ? at : beside);
    }
};
#endif
