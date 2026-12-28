#pragma once

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_boundary {
    float level PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Coverage at the edge. A side of the mask holds at most 16,384 texels where it repeats and 32,767 elsewhere") USUAL(0.5F, 0.5F);
    uint32_t channel MEANING("Channel of the mask");
} Relief_boundary;

typedef struct Chart_padding {
    metal_grid_origin first MEANING("Texel of the sources under the first one of the outputs");
    uint32_t squared_radius MEANING("Greatest distance to a donor, in texels squared");
    uint32_t kept MEANING("Bit of each channel that stays as it is, four to a plane");
} Chart_padding;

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

typedef struct imaging_carried_planes {
    metal_grid_origin source MEANING("Texel of the raster under the first one of the sources");
    metal_grid_origin output MEANING("Texel of the raster under the first one of the outputs");
    packed_float2 beyond MEANING("Column and row of the raster under the corner of the far sources, those of source where the surface goes on in this tile, and -4096 and 0 in the tile to the left "
                                 "of one 4,096 wide. Each tile takes a pass of its own");
    uint32_t coverage MEANING("Channel of the picture of coverage. A texel covered in part keeps that share of its own value");
    imaging_carried_lane lanes MEANING("Every channel, four to a plane")[4 * relief_planes];
} imaging_carried_planes;

static_assert(sizeof(Relief_boundary) == 8U && alignof(Relief_boundary) == 4U);
static_assert(sizeof(Chart_padding) == 16U && alignof(Chart_padding) == 4U);
static_assert(sizeof(imaging_continuation) == 32U && alignof(imaging_continuation) == 4U);
static_assert(sizeof(imaging_carried_lane) == 20U && sizeof(imaging_carried_planes) == 668U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Covered_nearest {
    const device packed_ushort2* sites;
    uint width;

    auto operator()(const uint2 at) const -> uint2 {
        const uint2 site = sites != nullptr ? uint2(ushort2(sites[at.y * width + at.x])) : at;
        return site.x != USHRT_MAX ? site : at;
    }
};

struct Chart_texels {
    metal::texture2d<uint, metal::access::read> charts;
    Covered_nearest covered;

    auto chart(const uint2 at) const -> uint { return metal::is_null_texture(charts) ? 0U : charts.read(covered(at)).x; }

    template <typename Visit>
    auto each_run(const uint2 first, const uint2 step, const uint length, const Visit visit) const -> void {
        fold(Steps<uint(SHRT_MAX)>(length), uint2(0U, chart(first)), [&](const uint place, const uint2 run) {
            const uint end = place + 1U;
            const uint next = end < length ? chart(first + end * step) : run.y;
            const bool ends = end == length || next != run.y;
            ends ? visit(run.x, end - run.x) : void();
            return ends ? uint2(end, next) : run;
        });
    }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto edge_distance(const float2 site, const float inset, const float2 fall, const float sense, const float2 texel_size) -> float4 {
    constexpr float half_texel = 0.5F;
    const float2 outward = metal::any(fall != 0.0F) ? metal::normalize(fall) : sense * metal::normalize(site);
    const float2 along = float2(-outward.y, outward.x) * texel_size;
    const float2 offset = (site - inset * outward) * texel_size;
    const float lateral = metal::dot(offset, along) / metal::length_squared(along);
    const float held = metal::clamp(lateral, -half_texel, half_texel);
    const float2 reach = offset - held * along;
    const float2 facing = held == lateral ? metal::normalize(outward / texel_size) : sense * safe_normalize(reach);
    return float4(sense * metal::length(reach), facing, 1.0F);
}

#endif
