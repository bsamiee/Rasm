#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_spatial_guides_constant = 6 };

#ifdef __METAL_VERSION__
constant bool material_spatial_guides [[function_constant(material_spatial_guides_constant)]];
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_field_map {
    DEVICE_POINTER(void) source MEANING("Address of a texture handle on a plane, or of a field grid and its chain on a body");
    imaging_relief_domain domain;
    packed_float2 origin MEANING("Point of the material plane in meters under the first corner of the map");
#ifdef __METAL_VERSION__
    auto picture() const -> metal::texture2d<float> { return static_cast<const device Texture_picture*>(source)->texture; }

    auto operator()(const Surface_location& at) const -> Dual<2>;
    auto mean(float2 middle, metal::float2x2 sides) const -> float;
#endif
} material_field_map;

typedef struct SLOT(guide) material_guide {
    material_field_map map SUPPLIED("Prepared from the field on the bare surface, before relief and shelter");
    field_response response;
    uint32_t field MEANING("Field followed, counted from 1, 0 where the response alone gives one value everywhere");
    field_lane lane;
    packed_float2 extent PARAMETER(parameter_unit_meter,
        0.0F,
        INFINITY,
        "Width and height of the field frame around the origin, 0 for the domain or the program width on points alone. A plane repeats on a tile and holds its border elsewhere. "
        "A body reads the field at the point itself");
#ifdef __METAL_VERSION__
    auto stated() const -> bool { return field != 0U || response.knots.count != 0U; }

    auto operator()(const Surface_location& at) const -> Dual<2>;
    auto edge(const Surface_location& at) const -> Dual<2>;
    auto mean(float3 middle, metal::float2x3 sides) const -> float;
    auto mean(float3 middle, metal::float2x2 sides) const -> float;
    auto mean(float2 middle, metal::float2x2 sides) const -> float;
#endif
} material_guide;

static_assert(sizeof(material_field_map) == 32U);
static_assert(sizeof(material_guide) == 72U && alignof(material_guide) == 8U && __builtin_offsetof(material_guide, field) == 56U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto spatial_guides() -> bool { return is_function_constant_defined(material_spatial_guides) && material_spatial_guides; }

[[visible, gnu::noinline]] auto material_guide_sample(const device void* source, const Surface_location& at) -> Field_sample;

inline auto material_field_map::operator()(const Surface_location& at) const -> Dual<2> {
    const auto texture = picture();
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
    const auto texture = picture();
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

inline auto material_guide::operator()(const Surface_location& at) const -> Dual<2> {
    return response(field == 0U ? Dual<2>() : spatial_guides() ? material_guide_sample(map.source, at).lane(lane) : map(at));
}

MEANING("The distance from an edge it holds, as the way to an edge that leaves the same share of the pixel below 0, since the mean of a distance loses what is thinner than a pixel") inline auto
material_guide::edge(const Surface_location& at) const -> Dual<2> {
    const Dual<2> found = (*this)(at);
    const float2 pitch(map.domain.texel_size);
    const float width = at.footprint();
    const float breadth = spatial_guides() || field == 0U ? 1.0F : width / metal::min(pitch.x, pitch.y);
    const auto counted = [&] {
        const float level = metal::max(metal::log2(breadth) - 3.0F, 0.0F);
        const float share = tapped_pixel([&](const float2 tap) {
            const auto body = [&] { return (*this)(at.shifted(at.dx * tap.x + at.dy * tap.y).widened(1.0F / float(Tapped_pixel::side))).value; };
            const auto plane = [&] {
                const float2 place = at.point.xy + at.dx.xy * tap.x + at.dy.xy * tap.y - float2(map.origin);
                return response(domain_sample(map.picture(), map.domain, place / pitch, level).x).x;
            };
            return (spatial_guides() ? body() : plane()) / width;
        }).share;
        const float away = width * metal::sin(metal::asin(1.0F - 2.0F * share) / 3.0F);
        const float2 heading = metal::any(found.slope != 0.0F) ? safe_normalize(found.slope) : float2(1.0F, 0.0F);
        return Dual<2>(share <= 0.0F ? metal::max(away, found.value) : share >= 1.0F ? metal::min(away, found.value) : away, width * heading);
    };
    return field != 0U && (spatial_guides() ? width > 0.0F : breadth > 1.0F) && metal::abs(found.value) < 2.0F * width ? counted() : found;
}

inline auto material_guide::mean(const float3 middle, const metal::float2x3 sides) const -> float {
    return spatial_guides() ? (*this)(Surface_location{middle, sides[0], sides[1]}).value : response(field != 0U ? map.mean(middle.xy, metal::float2x2(sides[0].xy, sides[1].xy)) : 0.0F).x;
}

inline auto material_guide::mean(const float3 middle, const metal::float2x2 sides) const -> float { return mean(middle, metal::float2x3(float3(sides[0], 0.0F), float3(sides[1], 0.0F))); }

inline auto material_guide::mean(const float2 middle, const metal::float2x2 sides) const -> float { return mean(float3(middle, 0.0F), sides); }

#endif
