#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <math.h>
#include <simd/vector_types.h>
#include <stdbool.h>
#include <stdint.h>
#endif

#include "forms.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/surfaces/properties.h"
#include "regions.h"
#include "styles.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum effect_layer_content : uint32_t { effect_layer_content_beneath, effect_layer_content_color, effect_layer_content_emission } effect_layer_content;

typedef struct effect_layer_light {
    metal_studio room MEANING("Room the body mirrors, its sky toward the top of the layer");
    packed_float2 surroundings MEANING("Share of the room a rim takes from the picture around it, and points outward that is read");
    packed_float2 origin MEANING("Place of the layer's corner among the lamps, in points right and down");
    float white PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Luminance of white in cd/m2, against which a glowing body is seen") USUAL(80.0F, 200.0F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, effect_layer_most_lamps, "metal_light rows after the record. Their lengths are points, x to the right, y up and z toward the viewer");
} effect_layer_light;

typedef struct effect_layer_backing {
    float thickness MEANING("Points between the back and the face, before its rim, dome and figures");
    float distance MEANING("Points of air from the back to what lies behind");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the back") USUAL(0.0F, 0.6F);
    float saturation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the color of what passes") USUAL(0.0F, 2.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light of what passes") USUAL(0.5F, 1.5F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body over the layer");
    float legibility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the body flattens and clears where letters or lines lie behind it");
    packed_float2 contrast MEANING("Step between neighboring pixels at which a letter starts and is certain");
} effect_layer_backing;

typedef struct effect_layer_body {
    metal_surface_properties material MEANING("What the body is made of, its lengths in points");
    effect_layer_backing backing;
    effect_layer_light light;
    effect_layer_outline outline;
    effect_layer_face front;
    effect_layer_face back MEANING("Figures of the back, raised away from the viewer");
    packed_float2 glints MEANING("Facets on a square point that can flash alone, and the perceptual roughness of each");
    effect_layer_content content MEANING("What the picture of the layer is: light from beneath, the color of the body, or light it gives off");
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows after the record");
    uint32_t styles PARAMETER(parameter_unit_one, 0U, effect_layer_most_styles, "effect_layer_style rows after the regions, drawn in order from the bottom up");
    uint32_t lines MEANING("effect_layer_line rows after the styles, before the lamps. The knots of the styles follow the lamps");
    uint32_t reserved;
} effect_layer_body;

static_assert(sizeof(effect_layer_light) == 80U && alignof(effect_layer_light) == 4U);
static_assert(sizeof(effect_layer_backing) == 36U && alignof(effect_layer_backing) == 4U);
static_assert(sizeof(effect_layer_body) == 832U && alignof(effect_layer_body) == 16U);
static_assert(__builtin_offsetof(effect_layer_body, light) == 356U && __builtin_offsetof(effect_layer_body, front) == 492U && __builtin_offsetof(effect_layer_body, glints) == 804U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

static inline metal_surface_properties effect_layer_material(const metal_surface_properties material, const float points) {
    metal_surface_properties placed = material;
    placed.transmission_depth *= points;
    placed.thickness *= points;
    placed.coat_thickness *= points;
    placed.subsurface_radius.xyz *= points;
    return placed;
}

static inline float effect_layer_roughness(const float radius, const float distance, const float index, const bool both_faces) {
    const float reach = distance * (index - 1.0F) * (both_faces ? 1.2083F : 0.70710678F);
    const float alpha = reach > 0.0F ? 0.5F * radius / reach : 0.0F;
    return sqrtf(alpha < 1.0F ? alpha : 1.0F);
}

#else

// --- [PATHS]

struct Layer_crossing {
    Layer_form form;
    float distance;

    auto operator()(const float index) const -> float2 {
        constexpr float grazing = 0.25F;
        const float bend = metal::max(index, 1.0F);
        const float3 inner = slope_normal(-form.back.slope);
        const float3 within = metal::refract(float3(0.0F, 0.0F, -1.0F), slope_normal(form.front.slope), 1.0F / bend);
        const float3 across = bend * (within - metal::dot(within, inner) * inner);
        const float3 beyond = across - metal::sqrt(metal::max(1.0F - metal::length_squared(across), 0.0F)) * inner;
        return form.depth() * within.xy / -within.z + distance * beyond.xy / metal::max(-beyond.z, grazing * metal::length(beyond.xy));
    }
};

static inline auto square_root(const metal::float2x2 squared) -> metal::float2x2 {
    const float root = metal::sqrt(metal::max(metal::determinant(squared), 0.0F));
    const float trace = squared[0].x + squared[1].y + 2.0F * root;
    return trace > 0.0F ? (squared + metal::float2x2(root)) * metal::rsqrt(trace) : metal::float2x2(0.0F);
}

static inline auto spread_behind(const Layer_crossing path, const float roughness, const float index, const float slope, const float pixel) -> metal::float2x2 {
    constexpr float least = 0x1p-4F;
    const float bend = index - 1.0F;
    const float reach = path.form.depth() / index + path.distance;
    const float3 across(slope * reach, bend * roughness * roughness * path.distance, pixel);
    const metal::float2x2 hidden = path.form.front.slope_covariance;
    const metal::float2x2 leaning = hidden - metal::float2x2(0.5F * (hidden[0].x + hidden[1].y));
    const metal::float2x2 turning = bend * (reach * path.form.front.curvature + path.distance * path.form.back.curvature);
    const float squeezed = metal::fdim(metal::length_squared(turning[0]) + metal::length_squared(turning[1]), 1.0F) / 6.0F;
    const metal::float2x2 squared =
        (bend * bend) * (reach * reach * leaning + path.distance * path.distance * path.form.back.slope_covariance) + metal::float2x2(0.5F * metal::dot(across * across, float3(1.0F, 1.0F, squeezed)));
    return squared[0].x + squared[1].y > least * pixel * pixel ? square_root(squared) : metal::float2x2(0.0F);
}

template <typename Content>
[[gnu::always_inline]] static inline auto seen_behind(
    const thread effect_layer_body& body, const effect_layer_backing backing, const Layer_crossing path, const float2 point, const float pixel, const float slope, const Content content) -> float4 {
    const float index = body.material.ior;
    const auto spread = spread_behind(path, backing.roughness, index, slope, pixel);
    const auto indices = refractive_index(index, body.material.dispersion);
    const auto bent = [&](const float length) { return path(indices({float4(length), 0.0F}).x); };
    const float smallest = metal::sqrt(metal::max(metal::determinant(spread), pixel * pixel));
    const float lanes = body.material.dispersion > 0.0F ? metal::ceil(metal::length(bent(visible_light.shortest) - bent(visible_light.longest)) / smallest) : 0.0F;
    const auto split = [&] {
        const float count = metal::min(lanes, float(visible_light.count));
        return dispersed(uint(count), [&](const float length) { return content(point + bent(length), spread, count); });
    };
    const float4 seen = lanes > 1.0F ? split() : content(point + path(index), spread, 1.0F);
    const float gray = rec709_luma(seen.rgb);
    return float4(backing.brightness * metal::max(metal::mix(float3(gray), seen.rgb, backing.saturation), 0.0F), seen.a);
}

// --- [LIGHT]

template <typename Room, typename Beside>
struct Bordered_room {
    Room room;
    Beside beside;
    float share;

    auto reflected(const shading::Mirror_lobe lobe) const -> float3 {
        const float part = share * (1.0F - metal::saturate(lobe.axis.z));
        const auto bordered = [&] {
            const float4 seen = beside(lobe);
            return part * seen.rgb + (1.0F - part * seen.a) * room.reflected(lobe);
        };
        return part > 0.0F ? bordered() : room.reflected(lobe);
    }

    auto irradiance(const float3 normal) const -> float3 { return room.irradiance(normal); }
};

template <typename Room, typename Beside>
Bordered_room(Room, Beside, float) -> Bordered_room<Room, Beside>;

static inline auto slope_moments(const Dual<2> height) -> shading::Slope_moments {
    const metal::float2x2 hidden = height.slope_covariance;
    return {height.slope, 0.5F * (hidden[0].x + hidden[1].y), float2(0.5F * (hidden[0].x - hidden[1].y), hidden[1].x)};
}

template <typename Content>
[[gnu::always_inline]] static inline auto lit_body(const thread effect_layer_body& body,
    const effect_layer_backing backing,
    const device metal_light* const lamps,
    const Layer_form form,
    const float2 point,
    const float pixel,
    const float3 own,
    const Content content) -> Lit_layer {
    using namespace shading;
    const float3 toward(0.0F, 0.0F, 1.0F);
    const float4 upright(M_SQRT1_2_F, 0.0F, 0.0F, M_SQRT1_2_F);
    const Tangent_plane plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, -1.0F, 0.0F), toward};
    const Layer_crossing path{form, backing.distance};
    const auto placed = with<&metal_surface_properties::thickness, &metal_surface_properties::thin_wall>(body.material, form.depth(), 1.0F);
    const auto pictured = [&]() -> metal_surface_properties {
        switch (body.content) {
        case effect_layer_content_beneath:
            return placed;
        case effect_layer_content_color:
            return with<&metal_surface_properties::base>(placed, float4(own, placed.base.a));
        case effect_layer_content_emission:
            return with<&metal_surface_properties::emission>(placed, float4(own, placed.emission.a));
        }
    };
    const auto material = pictured();
    const auto beneath = [&](const Mirror_lobe lobe) __attribute__((always_inline)) { return seen_behind(body, backing, path, point, pixel, lobe.slope(), content).rgb; };
    const auto beside = [&](const Mirror_lobe lobe) __attribute__((always_inline)) {
        const float reach = body.light.surroundings.y;
        return content(point + reach * float2(lobe.axis.x, -lobe.axis.y), metal::float2x2(M_SQRT1_2_F * lobe.slope() * reach), 1.0F);
    };
    const float2 corner = float2(body.light.origin) + point;
    const Surroundings lit{
        Bordered_room{Studio{body.light.room, upright}, beside, body.light.surroundings.x},
        Lamps<effect_layer_most_lamps, const device metal_light*>{lamps, body.light.lamps},
        float3(corner.x, -corner.y, form.depth() + backing.distance)
    };
    const Backed_surroundings around{lit, toward, beneath};
    const Slope_moments moments = slope_moments(form.front);
    const Glints glints{point, metal::float2x2(pixel), body.glints.x, body.glints.y};
    const float3 light = Lit_surface::facing(material, {.base = moments, .coat = moments}, plane, toward, glints).lit(around, toward, 1.0F, body.light.white);
    const float clear = material.transmission.a * (1.0F - material.conductor.a);
    const auto backed = [&] { return metal::mix(1.0F, content(point + path(material.ior), metal::float2x2(0.0F), 1.0F).a, clear); };
    return {float4(float3(0.0F), clear > 0.0F ? backed() : 1.0F), light};
}

// --- [LEGIBILITY]

template <typename Content>
[[gnu::always_inline]] static inline auto lettered(const effect_layer_backing backing, const float2 point, const float pixel, const Content content) -> float {
    const auto step = [&](const float2 offset) {
        const float4 first = content(point + offset);
        const float4 last = content(point - offset);
        return metal::length(unpremultiply(first).rgb - unpremultiply(last).rgb) + metal::abs(first.a - last.a);
    };
    const float edge = metal::max(step(float2(pixel, 0.0F)), step(float2(0.0F, pixel)));
    return backing.contrast.x < backing.contrast.y ? metal::smoothstep(backing.contrast.x, backing.contrast.y, edge) : metal::step(backing.contrast.x, edge);
}

static inline auto flattened(const Dual<2> height, const float share) -> Dual<2> {
    return {height.value, share * height.slope, share * height.curvature, height.variance, share * share * height.slope_covariance};
}

// --- [OUTLINES]

struct Layer_edge {
    Shape_contour contour;
    float corner;
};

[[gnu::always_inline]] static inline auto edge_of(const effect_layer_outline outline, const Site at, const device effect_layer_region* const regions, const uint count) -> Layer_edge {
    constexpr float far_inside = 0x1p20F;
    const float2 extent = at.extent();
    const float2 middle = float2(outline.center) * extent;
    const float2 inverse = 1.0F / metal::max(float2(outline.stretch), FLT_EPSILON);
    const float2 point = middle + (at.position - at.bounds.xy - middle) * inverse;
    const auto radius = [&](const effect_layer_region region) { return corner_extent(0.5F * region.rectangle.zw, corner_radius(region.radii, point - region_middle(region))); };
    const auto around = [&]() -> Layer_edge {
        const auto joined =
            regions_joined(point, [&](const uint index) { return regions[index]; }, count, outline.flow, 0.0F, [&](const uint index, const Shape_contour) { return radius(regions[index]); });
        return {joined.contour(), joined.mixed()};
    };
    const auto found = [&]() -> Layer_edge {
        switch (outline.source) {
        case effect_layer_outline_source_bounds:
            return {Shape_contour::of(Rounded_rectangle{0.5F * extent, float4(0.0F), 0.0F}, point - 0.5F * extent), 0.0F};
        case effect_layer_outline_source_regions:
            return around();
        case effect_layer_outline_source_alpha:
            return {{-far_inside, float2(0.0F)}, 0.0F};
        case effect_layer_outline_source_shape:
            return {region_contour(at, regions[0]), radius(regions[0])};
        }
    };
    const Layer_edge edge = found();
    const float2 slope = edge.contour.slope * inverse;
    const float steepness = metal::any(slope != 0.0F) ? metal::length(slope) : 1.0F;
    return {{edge.contour.distance / steepness, slope / steepness, edge.contour.width}, edge.corner};
}

// --- [BODIES]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_body& body, const Layer_site<Layer> at) -> Lit_layer {
    const Site site = at.site;
    const float2 origin = site.bounds.xy;
    const float2 point = site.position - origin;
    const float4 under = site.linear(at.center());
    const Layer_rows rows = Layer_rows::after(site.payload, body.regions, body.styles, body.lines, body.light.lamps);
    const Layer_stack bare{under, float4(0.0F), 0.0F};
    const auto tap = at.clamped_linear();
    const auto sharp = [&](const float2 place) { return tap(origin + place); };
    const auto content = [&](const float2 place, const metal::float2x2 spread, const float lanes) __attribute__((always_inline)) {
        const Site shared = with<&Site::reads>(site, uint(metal::max(float(site.reads) / lanes, 1.0F)));
        return Layer_site<Layer>{shared, at.layer}.soft(origin + place, spread);
    };
    const auto read = [&](const effect_layer_relief_source source, const float2 place) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto shown = [&] {
            const float4 color = sharp(place);
            return source == effect_layer_relief_source_alpha ? color.a : rec709_luma(color.rgb);
        };
        return source == effect_layer_relief_source_picture ? float(site.image.sample(linear, place / site.extent()).r) : shown();
    };
    const auto lit = [&]() __attribute__((always_inline)) -> Layer_stack {
        const effect_layer_backing backing = body.backing;
        const Layer_edge edge = edge_of(body.outline, site, rows.regions, body.regions);
        const Layer_form raised = formed(body.outline, body.front, body.back, backing.thickness, edge.contour, edge.corner, site.extent(), layer_place(point, site.pixel), read);
        const float share = backing.opacity * (body.outline.source == effect_layer_outline_source_alpha ? under.a : raised.coverage);
        const auto covered = [&]() __attribute__((always_inline)) -> Layer_stack {
            const float plain = backing.legibility > 0.0F ? 1.0F - backing.legibility * lettered(backing, point, site.pixel, sharp) : 1.0F;
            const Layer_form form{raised.contour, flattened(raised.front, plain), flattened(raised.back, plain), raised.coverage};
            const auto eased = with<&effect_layer_backing::distance, &effect_layer_backing::roughness>(backing, plain * backing.distance, metal::sqrt(plain) * backing.roughness);
            const float4 own = unpremultiply(under);
            const Lit_layer seen = lit_body(body, eased, rows.lamps, form, point, site.pixel, own.rgb, content);
            const float held = body.content == effect_layer_content_beneath ? share : share * own.a;
            return {under, held * seen.matter, held, held * seen.light};
        };
        return share > 0.0F ? covered() : bare;
    };
    const Layer_stack start = body.backing.opacity > 0.0F ? lit() : bare;
    const auto adorned = [&]() __attribute__((always_inline)) {
        const float2 corner = float2(body.light.origin) + point;
        const float2 inverse = 1.0F / metal::max(float2(body.outline.stretch), FLT_EPSILON);
        const Styled_shape shape{at, body.outline.source, rows.regions, body.regions, body.outline.flow, float2(body.outline.center) * site.extent(), inverse};
        const float inside = shape.drawn_by_opacity() ? under.a : shape.covered(float2(0.0F), 0.0F, 0.0F);
        return styled(rows, body.styles, shape, Style_lamps{rows.lamps, body.light.lamps, float3(corner.x, -corner.y, 0.0F)}, inside, start).finished();
    };
    return body.styles > 0U ? adorned() : start.finished();
}

#endif
