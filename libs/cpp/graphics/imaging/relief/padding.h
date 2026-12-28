#pragma once

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONTINUATIONS]

typedef struct imaging_continuation {
    metal_grid_origin at MEANING("Texel past a chart, counted from the corner of the raster");
    packed_float2 texel MEANING("Column and row where the surface goes on, the center of the first texel at one half. Outside the far sources the nearest covered texel stays");
    packed_float2 right MEANING("Texels moved there for one texel to the right here");
    packed_float2 down MEANING("Texels moved there for one texel down here");
} imaging_continuation;

typedef enum __attribute__((enum_extensibility(closed))) imaging_turn : uint32_t {
    imaging_turn_none MEANING("Stays as it is and is blended between texels"),
    imaging_turn_kept MEANING("Belongs to the texel itself, as coverage does, and is not carried"),
    imaging_turn_name MEANING("Names a thing, so it is taken whole from the closest texel"),
    imaging_turn_vector_down MEANING("Lane of a vector in the plane, right and down"),
    imaging_turn_vector_up MEANING("Lane of a vector in the plane, right and up"),
    imaging_turn_moment MEANING("Lane of a vector at twice the angle of a direction, y down"),
    imaging_turn_axis MEANING("Angle of a line in radians, y up, within a quarter turn of 0")
} imaging_turn;

typedef struct imaging_carried_lane {
    imaging_turn turn;
    uint32_t lanes MEANING("Channels of the same plane with the first and the second lane of its vector. A lane whose partner lies elsewhere cannot turn and keeps the nearest covered texel")[2];
    float scale MEANING("What a value is stored as: times this, plus the bias. Read where a channel turns");
    float bias;
} imaging_carried_lane;

// --- [PADDING]

typedef enum __attribute__((enum_extensibility(open))) imaging_padding_role : uint32_t {
    imaging_padding_role_mask MEANING("Picture whose channel marks the texels a chart covers") = 0U,
    imaging_padding_role_planes MEANING("First of 8 planes laid out as the mask, the others in the roles after it") = 1U,
    imaging_padding_role_continuations MEANING("Rows of imaging_continuation, one for each texel past a chart whose surface goes on in another") = imaging_padding_role_planes + relief_planes,
    imaging_padding_role_far_mask MEANING("Mask of the tile the surface goes on in, laid out as the first one. Without it the surface goes on in the same planes. "
                                          "Where it goes on in several tiles, each further one takes a run over the planes the last one padded, with a reach of 0") = imaging_padding_role_continuations
        + 1U,
    imaging_padding_role_far_planes MEANING("First of the 8 planes of that tile") = imaging_padding_role_far_mask + 1U,
    imaging_padding_role_padded MEANING("First of the 8 padded planes, in the order of their sources") = imaging_padding_role_far_planes + relief_planes,
    imaging_padding_role_count = imaging_padding_role_padded + relief_planes
} imaging_padding_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_padding_numbers : uint32_t {
    imaging_padding_numbers_real,
    imaging_padding_numbers_signed,
    imaging_padding_numbers_unsigned
} imaging_padding_numbers;

typedef struct imaging_padding {
    float threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A texel is covered where its channel lies above this");
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the mask. A texel covered in part keeps that share of its own value");
    uint32_t reach PARAMETER(parameter_unit_pixel, 0, relief_side, "Texels past a chart that take the value of the covered one nearest to them. Farther ones keep their own") USUAL(2, 32);
    imaging_padding_numbers numbers MEANING("Numbers the planes hold. Integers name things and are never blended");
    uint32_t continuations MEANING("Rows of continuations, 0 for none. A texel takes its value from where the surface goes on, turned with it, and only the others from the nearest texel");
    metal_grid_origin first MEANING("Texel of the planes under the first padded one, where the planes reach past the picture asked for");
    uint32_t width MEANING("Texels across the mask and the planes, 0 for those of the padded ones");
    uint32_t height;
    metal_grid_origin corner MEANING("Texel of the raster under the first one of the planes. Continuations count from the corner of the raster");
    packed_float2 beyond MEANING("Column and row of the raster under the corner of the far planes, -4096 and 0 for the tile to the left of one 4,096 wide. Not read without a far mask");
    imaging_carried_lane lanes MEANING("What each channel holds, four to a plane, which says how it turns or that it stays as it is")[4 * relief_planes];
} imaging_padding;

static_assert(sizeof(imaging_continuation) == 32U && alignof(imaging_continuation) == 4U);
static_assert(sizeof(imaging_carried_lane) == 20U && sizeof(imaging_padding) == 692U && alignof(imaging_padding) == 4U);
static_assert(__builtin_offsetof(imaging_padding, first) == 20U && __builtin_offsetof(imaging_padding, corner) == 36U && __builtin_offsetof(imaging_padding, lanes) == 52U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that carry planes past the edges of their charts, so a filter or a mip level across an edge reads no gap") size_t imaging_padding_plan(
    const imaging_padding* _Nonnull padding, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Covered_texels {
    int2 base;
    float4 shares;
    bool4 covered;

    auto corner(const int index) const -> int2 { return base + int2(index & 1, index >> 1); }

    auto weights() const -> float4 { return metal::select(float4(0.0F), shares, covered); }

    auto total() const -> float { return metal::dot(weights(), float4(1.0F)); }

    auto closest() const -> uint2 { return uint2(corner(highest_lane(weights()))); }

    auto sum(const metal::texture2d<float, metal::access::read> source) const -> float4 {
        const float4 held = weights();
        return unrolled<0, 4>(float4(0.0F), [&](const int index, const float4 sum) { return held[index] > 0.0F ? sum + held[index] * source.read(uint2(corner(index))) : sum; });
    }
};

struct Covered_sites {
    const device packed_ushort2* sites MEANING("Texel of a chart that stands for each texel, USHRT_MAX where there is none. Null where every texel is covered");
    uint2 extent;

    auto site(const uint2 texel) const -> uint2 { return sites != nullptr ? uint2(ushort2(sites[texel.y * extent.x + texel.x])) : texel; }

    auto covers(const uint2 texel) const -> bool { return metal::all(texel < extent) && metal::all(site(texel) == texel); }

    auto nearest(const uint2 texel) const -> uint2 {
        const uint2 held = site(texel);
        return held.x != USHRT_MAX ? held : texel;
    }

    auto around(const float2 point) const -> Covered_texels {
        const bool near = metal::all(point > -1.0F && point < float2(extent));
        const int2 base = int2(metal::floor(near ? point : float2(-2.0F)));
        const float2 share = metal::fract(point);
        const float2 along(1.0F - share.x, share.x);
        const auto covered = lanes_of<4, bool>([&](const int index) { return covers(uint2(base + int2(index & 1, index >> 1))); });
        return {base, float4(along * (1.0F - share.y), along * share.y), covered};
    }

    auto beyond(const imaging_continuation row) const -> Covered_texels { return around(float2(row.texel) - 0.5F); }
};

struct Chart_turn {
    float2 across;
    float hand;

    static auto of(const float2 right, const float2 down) -> Chart_turn {
        const float hand = wedge(right, down) < 0.0F ? -1.0F : 1.0F;
        return {safe_normalize(right + hand * float2(down.y, -down.x)), hand};
    }

    auto doubled() const -> Chart_turn { return {float2(across.x * across.x - across.y * across.y, 2.0F * across.x * across.y), hand}; }

    auto vector(const float2 there) const -> float2 { return there * rotation(across) * float2(1.0F, hand); }

    auto axis(const float there) const -> float {
        const float angle = hand * (there + metal::precise::atan2(across.y, across.x));
        return angle - M_PI_F * metal::rint(angle * M_1_PI_F);
    }

    auto carried(const imaging_turn turn, const float2 there) const -> float2 {
        constexpr float2 up(1.0F, -1.0F);
        switch (turn) {
        case imaging_turn_none:
        case imaging_turn_kept:
        case imaging_turn_name:
        case imaging_turn_axis:
            return there;
        case imaging_turn_vector_down:
            return vector(there);
        case imaging_turn_vector_up:
            return up * vector(up * there);
        case imaging_turn_moment:
            return doubled().vector(there);
        }
    }
};

#endif
