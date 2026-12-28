#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_field_map {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> texture;
#else
    void* _Nullable texture MEANING("Value of the field and the variance a texel hides, with every mip level");
#endif
    imaging_relief_domain domain;
    packed_float2 origin MEANING("Point of the material plane in meters under the first corner of the map");
#ifdef __METAL_VERSION__
    auto operator()(Surface_location at) const -> Dual<2>;
    auto mean(float2 middle, metal::float2x2 sides) const -> float;
#endif
} material_field_map;

typedef struct SLOT(guide) material_guide {
    material_field_map map SUPPLIED("Prepared by the bake from the field");
    field_response response;
    uint32_t field MEANING("Field followed, counted from 1, 0 where the response alone gives one value everywhere");
    field_lane lane;
    packed_float2 extent PARAMETER(parameter_unit_meter,
        0.0F,
        INFINITY,
        "Width and height of the area prepared around the origin, for a figure read in the frame of a piece or of its stock. 0 prepares the baked domain, which repeats on a tile and keeps the value "
        "of its border past any other edge");
#ifdef __METAL_VERSION__
    auto stated() const -> bool { return field != 0U || response.knots.count != 0U; }

    auto operator()(Surface_location at) const -> Dual<2>;
    auto edge(Surface_location at) const -> Dual<2>;
    auto mean(float2 middle, metal::float2x2 sides) const -> float;
#endif
} material_guide;

static_assert(sizeof(material_field_map) == 32U);
static_assert(sizeof(material_guide) == 72U && alignof(material_guide) == 8U && __builtin_offsetof(material_guide, field) == 56U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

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

inline auto material_guide::operator()(const Surface_location at) const -> Dual<2> { return response(field != 0U ? map(at) : Dual<2>()); }

MEANING("The distance from an edge it holds, as the way to an edge that leaves the same share of the pixel below 0, since the mean of a distance loses what is thinner than a pixel") inline auto
material_guide::edge(const Surface_location at) const -> Dual<2> {
    const Dual<2> found = (*this)(at);
    const float2 pitch(map.domain.texel_size);
    const float width = at.footprint();
    const float breadth = width / metal::min(pitch.x, pitch.y);
    const auto counted = [&] {
        const float level = metal::max(metal::log2(breadth) - 3.0F, 0.0F);
        const float share = tapped_pixel([&](const float2 tap) {
            const float2 place = at.point.xy + at.dx.xy * tap.x + at.dy.xy * tap.y - float2(map.origin);
            return response(domain_sample(map.texture, map.domain, place / pitch, level).x).x / width;
        }).share;
        const float away = width * metal::sin(metal::asin(1.0F - 2.0F * share) / 3.0F);
        const float2 heading = metal::any(found.slope != 0.0F) ? safe_normalize(found.slope) : float2(1.0F, 0.0F);
        return Dual<2>(share <= 0.0F ? metal::max(away, found.value) : share >= 1.0F ? metal::min(away, found.value) : away, width * heading);
    };
    return field != 0U && breadth > 1.0F && metal::abs(found.value) < 2.0F * width ? counted() : found;
}

inline auto material_guide::mean(const float2 middle, const metal::float2x2 sides) const -> float { return response(field != 0U ? map.mean(middle, sides) : 0.0F).x; }

#endif
