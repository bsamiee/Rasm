#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_curve_knots = 8, material_rows_limit = 1U << 16U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CURVES]

typedef struct material_knot {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the field gives");
    float taken PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the control takes there");
} material_knot;

typedef struct material_curve {
    material_knot knots MEANING("Points of the curve by rising share. Two at one share make a step, or a corner where they are one point")[material_curve_knots];
    uint32_t count PARAMETER(parameter_unit_one, 0, material_curve_knots, "Points in use, below 2 for a straight line");
#ifdef __METAL_VERSION__
    auto operator()(float share) const -> float3;
    auto operator()(Dual<2> share) const -> Dual<2>;
#endif
} material_curve;

// --- [SLOTS]

typedef enum material_picture_content : uint32_t {
    material_picture_content_data MEANING("Numbers, taken as they are stored"),
    material_picture_content_color MEANING("Color, taken into linear Rec.709")
} material_picture_content;

typedef struct material_picture_slot {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> texture;
    uint64_t path;
#else
    void* _Nullable texture MEANING("Texture on the device of the library, kept alive by the program");
    const char* _Nullable path MEANING("Path a design names the picture by");
#endif
    material_picture_content content;
    uint32_t reserved;
} material_picture_slot;

typedef struct material_field_map {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> texture;
#else
    void* _Nullable texture MEANING("Share the field gives and the variance a texel hides, with every mip level");
#endif
    Relief_domain domain;
    packed_float2 origin MEANING("Point of the material plane in meters under the first corner of the map");
#ifdef __METAL_VERSION__
    auto operator()(Surface_location at) const -> Dual<2>;
    auto mean(float2 middle, metal::float2x2 sides) const -> float;
#endif
} material_field_map;

typedef struct material_guide {
    material_field_map map MEANING("Prepared by the bake from the field, empty in an authored record");
    material_curve curve MEANING("Way the guide follows the field between its ends");
    uint32_t field MEANING("Field followed, counted from 1, 0 where the guide holds least everywhere");
    uint32_t lane MEANING("Lane of the field, 0 to 3");
    float least MEANING("Value where the field gives 0, in the unit of the slot");
    float most MEANING("Value where the field gives 1");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width and height of the area prepared around the origin, for a figure read in the frame of a piece, 0 for the whole domain");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto operator()(Surface_location at) const -> Dual<2>;
    auto mean(float2 middle, metal::float2x2 sides) const -> float;
#endif
} material_guide;

#ifdef __METAL_VERSION__
#define ROWS_OF(row) const device row*
#else
#define ROWS_OF(row) const row* _Nullable
#endif

#define MATERIAL_ROWS(row) \
    typedef struct row##_rows { \
        ROWS_OF(row) first; \
        uint32_t count; \
        uint32_t reserved; \
    } row##_rows

static_assert(sizeof(material_curve) == 68U && sizeof(material_picture_slot) == 24U && sizeof(material_field_map) == 32U);
static_assert(sizeof(material_guide) == 128U && alignof(material_guide) == 8U && __builtin_offsetof(material_guide, field) == 100U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [CURVES]

inline auto material_curve::operator()(const float share) const -> float3 {
    const uint last = metal::min(count, uint(material_curve_knots)) - 1U;
    const auto knot = [&](const uint index) { return float2(knots[index].share, knots[index].taken); };
    const auto drawn = [&] {
        const uint from = fold(Steps<material_curve_knots - 2>(last - 1U), 0U, [&](const uint index, const uint held) { return knots[index + 1U].share <= share ? index + 1U : held; });
        const float2 start = knot(from);
        const float2 span = knot(from + 1U) - start;
        const float2 before = start - knot(metal::max(from, 1U) - 1U);
        const float2 after = knot(metal::min(from + 2U, last)) - knot(from + 1U);
        const float steepness = safe_div(span.y, span.x);
        const auto joined = [&](const float2 beside) {
            const float other = beside.y / beside.x;
            const float parabola = (steepness * beside.x + other * span.x) / (beside.x + span.x);
            return beside.x > 0.0F ? (metal::sign(steepness) + metal::sign(other)) * metal::min3(metal::abs(steepness), metal::abs(other), 0.5F * metal::abs(parabola)) : steepness;
        };
        const float2 rates(joined(before), joined(after));
        const float t = metal::saturate(safe_div(share - start.x, span.x, 1.0F));
        const float2 excess(rates.x - steepness, rates.x + rates.y - 2.0F * steepness);
        const bool inside = share >= start.x && share < start.x + span.x;
        const float rate = rates.x + t * (3.0F * t * excess.y - 2.0F * (excess.x + excess.y));
        const float bend = safe_div(6.0F * t * excess.y - 2.0F * (excess.x + excess.y), span.x);
        return float3(start.y + span.x * t * (rates.x + t * (t * excess.y - excess.x - excess.y)) + (span.x > 0.0F ? 0.0F : t * span.y), float2(rate, bend) * float(inside));
    };
    return count > 1U ? drawn() : float3(share, 1.0F, 0.0F);
}

inline auto material_curve::operator()(const Dual<2> share) const -> Dual<2> {
    const Dual<2> held = saturate(share);
    const float3 bent = (*this)(held.value);
    return held.mapped(bent.x, bent.y, bent.z);
}

// --- [GUIDES]

inline auto material_field_map::operator()(const Surface_location at) const -> Dual<2> {
    constexpr float smoothed = 5.0F;
    const float2 pitch(domain.texel_size);
    const float2 point = (at.point.xy - float2(origin)) / pitch;
    const float width = at.footprint() / metal::min(pitch.x, pitch.y);
    const float level = metal::min(0.5F * metal::log2(metal::max(width * width / smoothed, 1.0F)), float(texture.get_num_mip_levels() - 1U));
    const uint below = uint(level);
    const float share = level - float(below);
    const auto fine = image_duals(texture, domain, point, below);
    const auto between = [&] {
        const auto coarse = image_duals(texture, domain, point, below + 1U);
        return with<&Dual<2>::variance>(mix(fine[0], coarse[0], share), metal::mix(fine[1].value, coarse[1].value, share));
    };
    const Dual<2> found = share > 0.0F ? between() : with<&Dual<2>::variance>(fine[0], fine[1].value);
    return found.pulled_back(metal::float2x2(at.dx.xy / pitch, at.dy.xy / pitch));
}

inline auto material_field_map::mean(const float2 middle, const metal::float2x2 sides) const -> float {
    constexpr float smoothed = 3.0F;
    const float2 pitch(domain.texel_size);
    const float finest = metal::min(pitch.x, pitch.y);
    const float2 lengths(metal::length(sides[0]), metal::length(sides[1]));
    const float2 along = lengths.x >= lengths.y ? sides[0] : sides[1];
    const float2 spans(metal::max(lengths.x, lengths.y), metal::max(metal::min(lengths.x, lengths.y), finest));
    const Steps<16U> taps(metal::max(metal::ceil(spans.x / spans.y), 1.0F));
    const float width = metal::max(spans.x / float(taps.count), spans.y) / finest;
    const float level = 0.5F * metal::log2(metal::max(width * width / smoothed, 1.0F));
    const float total = fold(taps, 0.0F, [&](const uint tap, const float held) {
        const float2 point = middle + along * ((float(tap) + 0.5F) / float(taps.count) - 0.5F);
        return held + domain_sample(texture, domain, (point - float2(origin)) / pitch, level).x;
    });
    return total / float(taps.count);
}

inline auto material_guide::operator()(const Surface_location at) const -> Dual<2> { return field != 0U ? curve(map(at)) * (most - least) + least : Dual<2>(least); }

inline auto material_guide::mean(const float2 middle, const metal::float2x2 sides) const -> float {
    return field != 0U ? metal::mix(least, most, curve(metal::saturate(map.mean(middle, sides))).x) : least;
}

// --- [ROWS]

template <auto Share, typename Rows>
static inline auto row_drawn(const Rows rows, const float rank) -> uint {
    const Steps<material_rows_limit> choices(rows.count);
    const auto weight = [&](const uint index) { return rows.first[index].*Share; };
    return weighted_index(choices, rank, fold(choices, 0.0F, [&](const uint index, const float held) { return held + weight(index); }), weight);
}

#endif
