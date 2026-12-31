#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"

#include "structure_tensor.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_stripes_most_texels = 1U << 14U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) imaging_stripes_role : uint32_t {
    imaging_stripes_role_stripes
    MEANING("Rows and marks counted at each texel, whole at the middle of a row and of a mark. Blue holds what the corner shared with the right, lower and lower right texels does: 1 "
            "where a row begins, -1 where one ends, 0.5 where directions turn too far to count and 2 where an outline passes. Alpha is the mean of the row wave nearby"),
    imaging_stripes_role_waves
    MEANING("Rows a texel to the right and down, marks a texel along the row, and in alpha the trust in the direction, plus 2, 4, 8 and 16 where an outline lies on the way to "
            "the right, left, lower and upper texel"),
    imaging_stripes_role_tone MEANING("Picture whose darkness moves rows and marks closer"),
    imaging_stripes_role_guides MEANING("What the rows follow, a role for each imaging_guide in its order. Straight rows where all are absent")
} imaging_stripes_role;

typedef struct SUBJECT(pattern) imaging_course {
    float hand PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the form is taken to have where nothing shows it") USUAL(-3.1415927F, 3.1415927F);
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which rows turn along the form. 0 lays them straight");
    float bordering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Rows that run along an outline before the rest lie along the hand. 0 lets every row follow the form") USUAL(0.0F, 5.0F);
    float smoothing PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Size of the detail that neither rows nor outlines follow") USUAL(0.001F, 0.02F);
    float faint PARAMETER(parameter_unit_one,
        0.0F,
        __FLT_MAX__,
        "Change for each pixel below which a place shows no direction of its own and takes the one around it. A drawn stroke this many times stronger reaches as many times farther")
        USUAL(0.003F, 0.03F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least step of lightness or color, 1 from black to white, taken for an outline where none is supplied. 0 finds none") USUAL(0.03F, 0.2F);
    float slack PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance a row can stray as it moves with the picture before it is laid again. 0 lays every frame from nothing")
        USUAL(0.3F, 0.6F);
    float interval SUPPLIED("Seconds since the frame before");
    shading_motion_field motion SUPPLIED("What the picture of motion holds");
} imaging_course;

typedef struct SUBJECT(pattern) imaging_rows {
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in pieces") USUAL(0.0F, 0.5F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the rows from the form, 0 along it and a quarter turn around it") USUAL(-3.1415927F, 3.1415927F);
    float finest PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Times smaller than stated a piece is in full detail, and most times a piece at a point departs from its size") USUAL(1.0F, 10.0F);
    packed_float2 crowding LANES("rows", "pieces") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that by which rows close up, and by which pieces do along a row");
    packed_float4 weights PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Weights of the four channels of the picture of detail, whose sum with the ground is 1 in full detail");
    float ground PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Detail where all four channels are 0");
} imaging_rows;

typedef struct imaging_site {
    packed_float2 middle MEANING("Middle of a tessera or a letter in shares of the whole picture");
    uint16_t half_extent MEANING("Bits of 16-bit floats: half its length and its width in shares of the shorter side. One without either is left out")[2];
    uint16_t turn MEANING("Direction of its length from the right toward the bottom, out of 65,536 for a whole turn");
    uint16_t key MEANING("Key of its draws, which stays with it as it moves");
} imaging_site;

typedef struct imaging_stripes {
    float spacing PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Distance between rows in pixels of the picture") USUAL(1.0F, 4096.0F);
    float pitch PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Distance between marks along a row, in spacings") USUAL(0.05F, 256.0F);
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in marks");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the rows from the form, 0 along it and a quarter turn around it") USUAL(-3.1415927F, 3.1415927F);
    packed_float2 crowding MEANING("Share of the tone rows and marks take by moving closer, 0 for an even distance and 1 along a row for dots of one size that slide");
    float middle PARAMETER(parameter_unit_one, 0x1p-126F, 1.0F, "Darkness at which rows and marks lie at their stated distance") USUAL(0.01F, 1.0F);
    float reach PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Most times that distance shrinks or grows") USUAL(1.0F, 16.0F);
    packed_float4 tone MEANING("Weights of the four lanes of the tone picture whose sum with the ground is its darkness");
    float ground MEANING("Darkness where all four are 0");
    imaging_course course;
} imaging_stripes;

static_assert(sizeof(imaging_course) == 64U && alignof(imaging_course) == 4U && __builtin_offsetof(imaging_course, motion) == 32U);
static_assert(sizeof(imaging_rows) == 40U && sizeof(imaging_site) == 16U && alignof(imaging_site) == 4U);
static_assert(sizeof(imaging_stripes) == 116U && alignof(imaging_stripes) == 4U && __builtin_offsetof(imaging_stripes, course) == 52U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Texels of the solved pictures from row to row, where rows crowd at most so many times closer than their spacing") static inline float imaging_stripes_texels(const float closest) {
    return closest > 1.6F ? 2.5F * closest : 4.0F;
}

MEANING("Texels a side of the solved pictures takes for a spacing in pixels, more than the picture has where its rows lie closer than those texels, and no more than a picture can "
        "have") static inline uint32_t
imaging_stripes_side(const uint32_t side, const float spacing, const float closest) {
    const float scaled = __builtin_ceilf(imaging_stripes_texels(closest) / spacing * STATIC_CAST(float, side));
    const uint32_t most = side > imaging_stripes_most_texels ? side : imaging_stripes_most_texels;
    return scaled < 1.0F ? 1U : scaled < STATIC_CAST(float, most) ? STATIC_CAST(uint32_t, scaled) : most;
}

MEANING("Times closer than their spacing the rows crowd in the darkest places") static inline float imaging_stripes_crowded(const imaging_stripes rows) {
    const float closer = __builtin_powf(rows.middle, -rows.crowding.x);
    return closer < 1.0F ? 1.0F : closer > rows.reach ? rows.reach : closer;
}

[[gnu::nothrow]] size_t imaging_stripes_plan(
    const imaging_stripes* _Nonnull rows, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Stripe_wave {
    float2 across;
    float2 along;
    float trust;
    uint closed;

    static auto of(const float4 stored, const float stagger, const float aspect = 1.0F) -> Stripe_wave {
        const float2 across = stored.xy;
        const float2 course = metal::sqrt(aspect) * float2(across.y * aspect, -across.x / aspect);
        const uint closed = uint(stored.w) >> 1U;
        return {across, safe_div(stored.z, metal::length(across * float2(1.0F, aspect))) * course - stagger * across, stored.w - float(2U * closed), closed};
    }

    static auto stored(const float3 rates, const float trust, const bool4 closed) -> float4 { return float4(rates, trust + metal::dot(float4(closed), float4(2.0F, 4.0F, 8.0F, 16.0F))); }

    auto facing(const Stripe_wave other) const -> float { return metal::dot(across, other.across) < 0.0F ? -1.0F : 1.0F; }

    auto rise(const float2 offset) const -> float2 { return float2(metal::dot(across, offset), metal::dot(along, offset)); }

    auto turned(const float sense) const -> Stripe_wave { return {sense * across, sense * along, trust, closed}; }

    auto closes(const int2 step) const -> bool2 { return bool2((uint2(closed) >> (uint2(0U, 2U) + uint2(step < 0))) & 1U) && step != 0; }

    auto parted(const Stripe_wave beside, const int2 step) const -> bool { return metal::all(metal::abs(step) <= 1) && metal::all(closes(step) || beside.closes(-step).yx); }
};

struct Phase_mean {
    float2 first = float2(0.0F);
    float4 turns = float4(0.0F);
    float senses = 0.0F;
    float weight = 0.0F;

    auto joined(const float2 phases, const float sense, const float share) const -> Phase_mean {
        const float2 start = weight > 0.0F ? first : phases;
        const float2 away = 2.0F * (phases - start);
        return share > 0.0F ? Phase_mean{start, turns + share * float4(metal::cospi(away), metal::sinpi(away)), senses + share * sense, weight + share} : *this;
    }

    auto phases() const -> float2 { return weight > 0.0F ? first + metal::precise::atan2(turns.zw, turns.xy) / math_tau : float2(0.0F); }

    auto sense() const -> float { return metal::copysign(1.0F, senses); }
};

struct Contours {
    metal::texture2d<float, metal::access::read> lines;
    float2 scale;

    struct Line {
        float2 way;
        float2 across;

        auto distance() const -> float { return metal::length(way); }
    };

    static auto over(const metal::texture2d<float, metal::access::read> lines, const float2 extent) -> Contours {
        return {lines, metal::is_null_texture(lines) ? float2(1.0F) : extent / float2(texture_extent(lines))};
    }

    auto bound() const -> bool { return !metal::is_null_texture(lines); }

    auto nearest(const float2 place) const -> Line {
        constexpr float reach = 0.75F;
        const float4 line = clamped(lines, int2(metal::floor(place)));
        const float2 from = place - line.xy;
        const float beside = metal::max(metal::abs(wedge(line.zw, from)) - reach, 0.0F);
        return {metal::any(line.zw != 0.0F) ? float2(metal::dot(from, line.zw), beside) : float2(INFINITY), line.zw};
    }

    auto part(const float2 from, const float2 to) const -> bool {
        struct Walk {
            float at;
            bool crossed;
        };

        const auto met = [&] {
            const float2 way = (to - from) / scale;
            const float length = metal::length(way);
            const float2 course = safe_normalize(way);
            const auto stepped = [&](const uint, const Walk held) {
                const Line line = nearest(from / scale + held.at * course);
                const float next = metal::min(held.at + metal::max(line.distance(), 1.0F), length);
                const float passed = line.way.x + (next - held.at) * metal::dot(course, line.across);
                return Walk{next, line.way.y < 1.0F && line.way.x * passed < 0.0F};
            };
            return fold(Steps<64U>(), Walk{0.0F, false}, stepped, [&](const Walk held) { return !held.crossed && held.at < length; }).crossed;
        };
        return bound() && met();
    }
};

struct Solved_rows {
    Ruled_place place;
    float strayed;

    auto evened(const float width) const -> float { return metal::saturate(width - 2.0F * M_1_PI_F * metal::sinpi(metal::min(width, 1.0F)) * strayed); }
};

struct Stripe_jump {
    float sense MEANING("-1 where the rows are counted the other way there");
    int2 added MEANING("Marks and rows the count there is ahead");
};

struct Stripe_numbers {
    metal::texture2d<float, metal::access::read> stripes;
    metal::texture2d<float, metal::access::read> waves;
    Ruled_place place;
    float2 shift;
    float2 uv;
    float2 pixel;
    float stagger;

    auto beside(const float2 offset) const -> Stripe_jump {
        const float2 extent = float2(texture_extent(stripes));
        const float2 center = metal::clamp((uv + offset * pixel) * extent, float2(0.5F), extent - 0.5F);
        const int2 texel = int2(metal::floor(center));
        const Stripe_wave wave = Stripe_wave::of(clamped(waves, texel), stagger);
        const float sense = metal::dot(wave.across, place.across) < 0.0F ? -1.0F : 1.0F;
        const float2 phases = clamped(stripes, texel).xy + wave.rise(center - float2(texel) - 0.5F);
        const float2 expected = place.cell + float2(metal::dot(place.along, offset), metal::dot(place.across, offset));
        return {sense, int2(metal::rint(phases.yx - sense * expected))};
    }

    auto operator()(const int2 mark, const bool ended) const -> int2;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ruled_offset(const float2 along, const float2 across, const float2 cells) -> float2 {
    return safe_div(cells.x * float2(across.y, -across.x) + cells.y * float2(-along.y, along.x), float2(wedge(along, across)));
}

inline auto Stripe_numbers::operator()(const int2 mark, const bool ended) const -> int2 {
    const auto met = [&] {
        const Stripe_jump jump = beside(ruled_offset(place.along, place.across, float2(mark) - shift - place.cell));
        return int(jump.sense) * mark + jump.added;
    };
    return !ended || metal::is_null_texture(stripes) ? mark : met();
}

static inline auto stripe_beside(const float2 own, const float2 other, const float sense, const float2 rise) -> float2 {
    const float2 away = sense * other - own - rise;
    return own + rise + away - metal::rint(away);
}

static inline auto solved_rows(const metal::texture2d<float, metal::access::read> stripes,
    const metal::texture2d<float, metal::access::read> waves,
    const float2 uv,
    const float2 pixel,
    const float stagger,
    const Outline_marks outlines = {},
    const float aspect = 1.0F) -> Solved_rows {
    struct Corner {
        float4 held;
        Stripe_wave wave;
        int2 cell;
        float share;
    };

    struct Blend {
        Phase_mean mean;
        float2 across = float2(0.0F);
        float2 along = float2(0.0F);
        float strayed = 0.0F;
    };

    const float2 extent = float2(texture_extent(stripes));
    const float2 at = uv * extent - 0.5F;
    const float2 base = metal::floor(at);
    const float2 near = metal::round(at - base);
    const auto corners = collected<4U>([&](const uint index) {
        const float2 step = metal::abs(near - float2(uint2(index, index >> 1U) & 1U));
        const int2 cell = metal::clamp(int2(base + step), int2(0), int2(extent) - 1);
        const float2 shares = 1.0F - metal::abs(at - base - step);
        return Corner{stripes.read(uint2(cell)), Stripe_wave::of(waves.read(uint2(cell)), stagger, aspect), cell, metal::max(shares.x * shares.y, FLT_EPSILON)};
    });
    const auto parted = [&](const uint from, const uint to) { return corners[from].wave.parted(corners[to].wave, corners[to].cell - corners[from].cell); };
    const bool split = parted(0U, 1U) || parted(0U, 2U) || parted(1U, 3U) || parted(2U, 3U);
    const bool drawn = !metal::is_null_texture(outlines.sides);
    const auto met = [&](const uint index) { return !split || !(drawn ? outlines.between(uv, (float2(corners[index].cell) + 0.5F) / extent) : parted(0U, index)); };
    const bool4 reached(met(0U), met(1U), met(2U), met(3U));
    const uint first = reached.x ? 0U : reached.y ? 1U : reached.z ? 2U : reached.w ? 3U : 0U;
    const Stripe_wave ruling = corners[first].wave;
    const Blend blend = fold(Steps<4U>(), Blend{}, [&](const uint index, const Blend held) {
        const Corner corner = corners[index];
        const float sense = ruling.facing(corner.wave);
        const Stripe_wave turned = corner.wave.turned(sense);
        const float share = reached[index] || index == first ? corner.share : 0.0F;
        return Blend{
            held.mean.joined(sense * corner.held.xy + turned.rise(at - float2(corner.cell)), sense, share),
            held.across + share * turned.across,
            held.along + share * turned.along,
            held.strayed + share * corner.held.w
        };
    });
    const float2 texels = pixel * extent / blend.mean.weight;
    return {{blend.mean.phases().yx, blend.along * texels, blend.across * texels}, blend.strayed / blend.mean.weight};
}

#endif
