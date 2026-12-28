#pragma once

#include "exposure.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_motion_blur_tap_limit = 256, imaging_motion_tile_limit = 64, imaging_motion_neighbor_limit = 32, imaging_motion_choice_limit = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_motion_blur {
    imaging_shutter shutter;
    motion_field motion MEANING("How the picture of motion states it. What the poses of the camera state is left out of it");
    metal_depth_coding depth MEANING("How the picture of depth stores it");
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
#ifdef __cplusplus
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) imaging_motion_blur_role : uint32_t {
    imaging_motion_blur_role_scene MEANING("Linear light, premultiplied"),
    imaging_motion_blur_role_motion MEANING("Picture of motion, of any size. Without one only the camera moves"),
    imaging_motion_blur_role_depth MEANING("Distance along the view to each surface, which says what hides what. Without one all lies at one distance"),
    imaging_motion_blur_role_behind MEANING("Picture this operation made of what the scene hides. The alpha of the scene is then the share of a pixel it holds"),
    imaging_motion_blur_role_exposed MEANING("Finished picture of the part of the exposure before this one, read where the light of this one starts above 0"),
    imaging_motion_blur_role_picture MEANING("The finished picture, the mean over the exposure so far")
} imaging_motion_blur_role;

#pragma clang assume_nonnull begin

typedef struct imaging_motion_blur_scene {
    imaging_motion_blur blur;
    const metal_packed_float4x4* _Nullable poses MEANING("Each takes a pixel of the finished picture to the place in the scene's picture the camera sees there at that moment, for row vectors");
} imaging_motion_blur_scene;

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

static inline metal_packed_float4x4 imaging_camera_turned(const metal_projection_parameters lens, const metal_packed_quaternion turn) {
    const packed_float3 right = {1.0F - 2.0F * (turn.y * turn.y + turn.z * turn.z), 2.0F * (turn.x * turn.y + turn.z * turn.w), 2.0F * (turn.x * turn.z - turn.y * turn.w)};
    const packed_float3 up = {2.0F * (turn.x * turn.y - turn.z * turn.w), 1.0F - 2.0F * (turn.x * turn.x + turn.z * turn.z), 2.0F * (turn.y * turn.z + turn.x * turn.w)};
    const packed_float3 back = {2.0F * (turn.x * turn.z + turn.y * turn.w), 2.0F * (turn.y * turn.z - turn.x * turn.w), 1.0F - 2.0F * (turn.x * turn.x + turn.y * turn.y)};
    const packed_float2 step = {lens.size.x / (float)lens.width, lens.size.y / (float)lens.height};
    const packed_float2 corner = {lens.center.x - 0.5F * lens.size.x, lens.center.y + 0.5F * lens.size.y};
    const packed_float3 first = {corner.x * right.x + corner.y * up.x - back.x, corner.x * right.y + corner.y * up.y - back.y, corner.x * right.z + corner.y * up.z - back.z};
    const metal_packed_float4x4 pose = {
        .rows = {
            {right.x + corner.x * right.z, -(right.y + corner.y * right.z) * step.x / step.y, 0.0F, -step.x * right.z},
            {-(up.x + corner.x * up.z) * step.y / step.x, up.y + corner.y * up.z, 0.0F, step.y * up.z},
            {0.0F, 0.0F, 1.0F, 0.0F},
            {(first.x + corner.x * first.z) / step.x, -(first.y + corner.y * first.z) / step.y, 0.0F, -first.z}
        }
    };
    return pose;
}

#pragma clang diagnostic pop

[[gnu::nothrow]] MEANING("Passes that expose a picture while the camera and what it sees move") size_t
    imaging_motion_blur_plan(const imaging_motion_blur_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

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
    metal_depth_coding coding;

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

// --- [FRAME_BLUR]

enum { metal_motion_most_taps = 256, metal_motion_most_tile = 64, metal_motion_most_neighbors = 32 };

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_shutter {
    float exposure MEANING("Seconds from the first light to the last");
    float interval MEANING("Seconds between the two moments a motion vector joins");
    float opening MEANING("Share of the exposure the blades take to open, 0 for an electronic shutter");
    float closing MEANING("Share of the exposure the blades take to close");
    float phase MEANING("Exposures from the pictured moment to the middle of the exposure, -0.5 to end on it");
    packed_float2 readout MEANING("Seconds from the first column and row to the last, 0 for a global shutter");

#ifdef __METAL_VERSION__
    auto opened(const float light) const -> float {
        const float2 ramps = metal::saturate(float2(opening, closing));
        const float2 blades = ramps / metal::max(ramps.x + ramps.y, 1.0F);
        const float2 gathered = (1.0F - 0.5F * (blades.x + blades.y)) * float2(light, 1.0F - light);
        return gathered.x < 0.5F * blades.x   ? metal::sqrt(2.0F * blades.x * gathered.x)
               : gathered.y < 0.5F * blades.y ? 1.0F - metal::sqrt(2.0F * blades.y * gathered.y)
                                              : gathered.x + 0.5F * blades.x;
    }

    auto operator()(const float light, const float2 place) const -> float { return (exposure * (opened(light) - 0.5F + phase) + metal::dot(float2(readout), place - 0.5F)) / interval; }

    auto reach() const -> float { return (exposure * (0.5F + metal::abs(phase)) + 0.5F * (metal::abs(readout[0]) + metal::abs(readout[1]))) / interval; }
#endif
} metal_shutter;

typedef struct metal_motion_blur {
    metal_shutter shutter;
    float reach PARAMETER("px", 0.0F, INFINITY, "Farthest a point moves from its pictured place, at most 32 tiles");
    uint32_t taps PARAMETER("1", 1, metal_motion_most_taps, "Most moments of the exposure a pixel looks at") USUAL(8, 64);
    uint32_t tile PARAMETER("px", 1, metal_motion_most_tile, "Side of the tiles that hold the fastest motion") USUAL(8, 64);
    uint32_t frame;
} metal_motion_blur;

static_assert(sizeof(metal_shutter) == 28U && alignof(metal_shutter) == 4U);
static_assert(__builtin_offsetof(metal_shutter, exposure) == 0U && __builtin_offsetof(metal_shutter, readout) == 20U);
static_assert(sizeof(metal_motion_blur) == 44U && alignof(metal_motion_blur) == 4U);
static_assert(__builtin_offsetof(metal_motion_blur, reach) == 28U && __builtin_offsetof(metal_motion_blur, frame) == 40U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

// --- [TRAJECTORY_SAMPLING]

struct Motion_blur_sample {
    float4 color;
    float distance;
    float share;
};

template <typename Depth>
struct Motion_blur_sampler {
    metal::texture2d<float> source;
    metal::texture2d<float, metal::access::read> velocity;
    metal::texture2d<float, metal::access::read> maximum;
    Depth depth;
    float discontinuity;
    float reach;
    float span;
    uint tile;

    auto maximum_displacement() const -> float { return metal::min(reach, float(tile * uint(metal_motion_most_neighbors))); }

    auto clamp_velocity(const float2 motion) const -> float2 { return motion * metal::min(1.0F, maximum_displacement() / metal::max(metal::length(motion) * span, FLT_MIN)); }

    auto compare_depth(const float first, const float second) const -> int {
        const float gap = metal::isfinite(first) || metal::isfinite(second) ? second - first : 0.0F;
        return int(gap > discontinuity) - int(gap < -discontinuity);
    }

    auto find_neighbor_velocity(const float2 at, const float2 center_velocity, const float center) const -> float2 {
        const float2 last = float2(texture_extent(maximum) - 1U);
        const auto tile_at = [&](const float2 p) { return uint2(metal::clamp(metal::floor(p / float(tile)), float2(0.0F), last)); };
        constexpr uint widest = 2U * uint(metal_motion_most_neighbors) + 4U;
        const uint2 first = tile_at(at - maximum_displacement() - 1.0F);
        const uint2 window = tile_at(at + maximum_displacement() + 1.0F) - first + 1U;
        return fold(Steps<widest * widest>(window.x * window.y), center_velocity, [&](const uint index, const float2 held) {
            const uint2 place = first + uint2(index % window.x, index / window.x);
            const float4 candidate = maximum.read(place);
            const auto compared = [&] {
                const float2 moved = clamp_velocity(candidate.xy);
                const float2 low = float2(place * tile);
                const bool crosses = metal::all(metal::abs(at - metal::clamp(at, low, low + float(tile))) <= metal::abs(moved) * span + 1.0F);
                return crosses && metal::length_squared(moved - center_velocity) > metal::length_squared(held - center_velocity) ? moved : held;
            };
            return candidate.w > 0.0F && compare_depth(center, candidate.z) <= 0 ? compared() : held;
        });
    }

    auto sample_trajectory(const float2 at, const float2 motion, const float moment, const float center_depth) const -> Motion_blur_sample {
        const float2 p = metal::clamp(at + motion * moment, 0.5F, float2(texture_extent(velocity)) - 0.5F);
        const float3 moved = velocity.read(uint2(p)).xyz;
        const float share = metal::max(moved.z, float(HALF_EPSILON)) * (1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(p - clamp_velocity(moved.xy) * moment - at)));
        const float distance = depth(p);
        return {source.sample(flow_linear, share < 0.5F && compare_depth(distance, center_depth) > 0 ? at : p), distance, share};
    }

    auto sample(const float2 at, const float2 center_velocity, const float2 neighbor_velocity, const float moment, const float center_depth) const -> Motion_blur_sample {
        const Motion_blur_sample still = sample_trajectory(at, center_velocity, moment, center_depth);
        const auto layered = [&]() -> Motion_blur_sample {
            const Motion_blur_sample moving = sample_trajectory(at, neighbor_velocity, moment, center_depth);
            const bool hidden = compare_depth(moving.distance, still.distance) < 0;
            const Motion_blur_sample over = hidden ? still : moving;
            const Motion_blur_sample under = hidden ? moving : still;
            return {metal::mix(under.color, over.color, over.share), over.share > 0.5F ? over.distance : under.distance, metal::max(over.share, under.share)};
        };
        return metal::all(neighbor_velocity == center_velocity) ? still : layered();
    }

    auto sample(const float2 at, const float moment) const -> Motion_blur_sample {
        const float2 center_velocity = clamp_velocity(velocity.read(uint2(at)).xy);
        const float center_depth = depth(at);
        return sample(at, center_velocity, find_neighbor_velocity(at, center_velocity, center_depth), moment, center_depth);
    }
};

}

#endif
