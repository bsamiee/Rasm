#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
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
#include "graphics/shading/light/optics.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float effect_layer_farthest_exit = 4.0F;
PRESET float effect_layer_face_spread = 0.85440037F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum effect_layer_content : uint32_t { effect_layer_content_beneath, effect_layer_content_color, effect_layer_content_emission } effect_layer_content;

typedef struct SUBJECT(light) effect_layer_light {
    metal_studio room MEANING("Room the body mirrors, its sky toward the top of the layer");
    packed_float2 surroundings MEANING("Share of the room a rim takes from the picture around it, and points outward that is read");
    packed_float2 origin MEANING("Place of the layer's corner among the lamps, in points right and down");
    float white PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Luminance of white in cd/m2, against which a glowing body is seen") USUAL(80.0F, 200.0F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, effect_layer_most_lamps, "metal_light rows after the record. Their lengths are points, x to the right, y up and z toward the viewer");
} effect_layer_light;

typedef struct SUBJECT(light) effect_layer_backing {
    float thickness MEANING("Points between the back and the face, before its rim, dome and figures");
    float distance MEANING("Points of air from the back to what lies behind");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the back, beside the one the material states for the front") USUAL(0.0F, 0.6F);
    float saturation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the color of what passes") USUAL(0.0F, 2.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light of what passes") USUAL(0.5F, 1.5F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body over the layer, 0 for the layer itself with its styles");
    float legibility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the body flattens and clears where letters or lines lie behind it");
    packed_float2 contrast MEANING("Step between neighboring pixels at which a letter starts and is certain");
} effect_layer_backing;

typedef struct SUBJECT(light) effect_layer_body {
    metal_surface_properties material MEANING("What the body is made of and how rough its front is, its lengths in points");
    effect_layer_backing backing;
    effect_layer_light light;
    effect_layer_outline outline;
    effect_layer_face front;
    effect_layer_face back MEANING("Figures of the back, raised away from the viewer");
    packed_float2 glints MEANING("Facets on a square point that can flash alone, and the perceptual roughness of each");
    effect_layer_content content
        MEANING("What the picture of the layer is: light from beneath, the color of the body, or light it gives off. Where a coloring picture is clear, the material keeps its own color");
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows after the record");
    uint32_t styles PARAMETER(parameter_unit_one, 0U, effect_layer_most_styles, "effect_layer_style rows after the regions, drawn in order from the bottom up");
    uint32_t lines MEANING("effect_layer_line rows after the styles, before the lamps. The knots of the styles follow the lamps");
    packed_float2 lean MEANING("Slope the whole sheet leans by, right and down, as a card turned in the hand") USUAL(-0.5F, 0.5F);
} effect_layer_body;

typedef struct effect_layer_styles {
    effect_layer_body body MEANING("A layer without a body, whose rows are its regions, styles, lines, lamps and knots");
} effect_layer_styles;

static_assert(sizeof(effect_layer_light) == 80U && alignof(effect_layer_light) == 4U);
static_assert(sizeof(effect_layer_backing) == 36U && alignof(effect_layer_backing) == 4U);
static_assert(alignof(effect_layer_body) == 16U && __builtin_offsetof(effect_layer_body, light) == sizeof(metal_surface_properties) + sizeof(effect_layer_backing));
static_assert(__builtin_offsetof(effect_layer_body, glints) == __builtin_offsetof(effect_layer_body, front) + 2U * sizeof(effect_layer_face)
              && __builtin_offsetof(effect_layer_body, lines) == __builtin_offsetof(effect_layer_body, glints) + 20U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

static inline metal_surface_properties effect_layer_material(const metal_surface_properties material, const float points) {
    metal_surface_properties placed = material;
    placed.transmission_depth *= points;
    placed.thickness *= points;
    placed.coat_thickness *= points;
    placed.subsurface_radius.x *= points;
    placed.subsurface_radius.y *= points;
    placed.subsurface_radius.z *= points;
    return placed;
}

static inline float effect_layer_roughness(const float radius, const float distance, const float index, const float faces) {
    const float reach = effect_layer_face_spread * distance * (index - 1.0F) * __builtin_sqrtf(faces);
    const float alpha = reach > 0.0F ? 0.5F * radius / reach : 0.0F;
    return __builtin_sqrtf(alpha < 1.0F ? alpha : 1.0F);
}

MEANING("Whether what lies under a body is seen through it") static inline bool effect_layer_passes(const metal_surface_properties material, const effect_layer_content content) {
    return content == effect_layer_content_beneath && material.transmission.w * (1.0F - material.conductor.w) + material.subsurface.w > 0.0F;
}

static inline float effect_layer_body_reach(const effect_layer_body* const body) {
    const metal_surface_properties* const material = &body->material;
    const effect_layer_backing* const backing = &body->backing;
    const float index = __builtin_fmaxf(material->ior, 1.0F);
    const float figures = effect_layer_face_height(body->front) + effect_layer_face_height(body->back);
    const float depth = backing->thickness + __builtin_fabsf(body->outline.dome) + __builtin_fmaxf(-body->outline.rise, 0.0F) + figures;
    const float way = depth / index + backing->distance;
    const bool bends = body->outline.rise != 0.0F || body->outline.dome != 0.0F || figures > 0.0F || body->lean.x != 0.0F || body->lean.y != 0.0F;
    const float shift = bends ? depth * __builtin_sqrtf(index * index - 1.0F) + effect_layer_farthest_exit * backing->distance : 0.0F;
    const float front = material->roughness * material->roughness;
    const float back = backing->roughness * backing->roughness;
    const float rough = effect_layer_face_spread * (index - 1.0F) * __builtin_sqrtf(front * front * way * way + back * back * backing->distance * backing->distance);
    const float clouded = material->haze.w + material->subsurface.w + material->scattering.x + material->scattering.y + material->scattering.z;
    const float passed = effect_layer_passes(*material, body->content) ? shift + 3.0F * __builtin_fmaxf(rough, clouded > 0.0F ? 0.70710678F * way : 0.0F) : 0.0F;
    const float beside = body->light.surroundings.x > 0.0F ? body->light.surroundings.y * (1.0F + 4.2426407F * front) : 0.0F;
    return __builtin_fmaxf(__builtin_fmaxf(passed, beside), __builtin_fmaxf(body->front.relief.softness, body->back.relief.softness));
}

#else

// --- [PATHS]

struct Layer_exit {
    float2 offset;
    float passed;
};

struct Layer_crossing {
    Layer_form form;
    float distance;
    float index;
    Shape_contour wall;

    auto reach() const -> float { return form.depth() / index + distance; }

    auto operator()(const float density) const -> Layer_exit {
        const float bend = metal::max(density, 1.0F);
        const float3 outer = slope_normal(form.front.slope);
        const float3 inner = slope_normal(-form.back.slope);
        const float3 within = metal::refract(float3(0.0F, 0.0F, -1.0F), outer, 1.0F / bend);
        const float cosine = -metal::dot(within, inner);
        const float3 across = bend * (within + cosine * inner);
        const float3 beyond = across - metal::sqrt(metal::max(1.0F - metal::length_squared(across), 0.0F)) * inner;
        const float2 sideways = beyond.xy / metal::max(-beyond.z, metal::length(beyond.xy) / effect_layer_farthest_exit);
        const float level = 1.0F - dielectric_fresnel(outer.z, bend);
        const float2 crossed = form.depth() * within.xy / -within.z;
        const float past = wall.distance + metal::dot(wall.slope, crossed);
        const float returns = past > 0.0F && bend * bend > 2.0F ? safe_div(2.0F * (past + distance * metal::dot(wall.slope, sideways)), metal::length_squared(wall.slope)) : 0.0F;
        return {crossed + distance * sideways - returns * wall.slope, safe_div(1.0F - dielectric_fresnel(cosine, 1.0F, bend), level)};
    }

    auto spread(const shading::Microfacets front, const float back_roughness, const float pixel) const -> metal::float2x2 {
        constexpr float least = 0x1p-4F;
        const float bend = index - 1.0F;
        const float2 ways = bend * float2(reach(), distance);
        const float2 powers = ways * ways;
        const float back = back_roughness * back_roughness;
        const auto bounded = [](const metal::float2x2 hidden) { return hidden * (1.0F / metal::max(hidden[0].x + hidden[1].y, 1.0F)); };
        const auto square_root = [](const metal::float2x2 squared) {
            const float root = metal::sqrt(metal::max(metal::determinant(squared), 0.0F));
            return (squared + metal::float2x2(root)) * metal::rsqrt(squared[0].x + squared[1].y + 2.0F * root);
        };
        const metal::float2x2 grain(front.variance.x, front.variance.z, front.variance.z, front.variance.y);
        const metal::float2x2 facets = shading::double_crossing * (powers.x * grain + metal::float2x2(powers.y * back * back));
        const metal::float2x2 figures = powers.x * bounded(form.front.slope_covariance) + powers.y * bounded(form.back.slope_covariance);
        const metal::float2x2 stretched = metal::float2x2(1.0F) + ways.x * form.front.curvature + ways.y * form.back.curvature;
        const float squeezed = pixel * pixel * metal::fdim(metal::length_squared(stretched[0]) + metal::length_squared(stretched[1]), 2.0F) / 12.0F;
        const metal::float2x2 squared = facets + figures + metal::float2x2(squeezed);
        return squared[0].x + squared[1].y > least * pixel * pixel ? square_root(squared) : metal::float2x2(0.0F);
    }
};

struct Layer_passage {
    float4 through;
    float4 scattered;
    float passed = 1.0F;
    float narrow = 0.0F;

    auto operator()(const shading::Mirror_lobe lobe) const -> float3 {
        const float slope = lobe.slope();
        const float wide = lobe.diffuse ? 1.0F : metal::saturate((slope * slope - narrow) / (1.0F - narrow));
        return metal::mix(passed * through.rgb, scattered.rgb, wide);
    }
};

template <typename Content>
[[gnu::always_inline]] static inline auto seen_behind(const thread metal_surface_properties& material,
    const effect_layer_backing backing,
    const Layer_form form,
    const Shape_contour wall,
    const float2 point,
    const float pixel,
    const bool spreads,
    const Content content) -> Layer_passage {
    constexpr float widest = 0.9F;
    const Layer_crossing path{form, backing.distance, metal::max(material.ior, 1.0F), wall};
    const Layer_exit straight = path(path.index);
    const auto front = shading::Microfacets::rough(material.roughness, material.anisotropy);
    const auto spread = path.spread(front, backing.roughness, pixel);
    const auto indices = refractive_index(path.index, material.dispersion);
    const auto bent = [&](const float length) { return path(indices({float4(length), 0.0F}).x).offset; };
    const float smallest = metal::sqrt(metal::max(metal::determinant(spread), pixel * pixel));
    const float lanes = material.dispersion > 0.0F ? metal::ceil(metal::length(bent(visible_light.shortest) - bent(visible_light.longest)) / smallest) : 0.0F;
    const auto split = [&]() __attribute__((always_inline)) {
        const float count = metal::min(lanes, float(visible_light.count));
        return dispersed(uint(count), [&](const float length) __attribute__((always_inline)) { return content(point + bent(length), spread, count); });
    };
    const auto graded = [&](const float4 seen) { return float4(backing.brightness * metal::max(metal::mix(float3(luminance(seen.rgb)), seen.rgb, backing.saturation), 0.0F), seen.a); };
    const auto wide = [&]() __attribute__((always_inline)) { return graded(content(point + straight.offset, metal::float2x2(M_SQRT1_2_F * path.reach()), 1.0F)); };
    const float4 through = graded(lanes > 1.0F ? split() : content(point + straight.offset, spread, 1.0F));
    const float narrow = 4.0F * shading::crossing_spread(path.index - 1.0F) * (front.mean_variance() + form.front.slope_variance());
    return {through, spreads ? wide() : through, straight.passed, metal::min(narrow, widest)};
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

// --- [LIGHT]

static inline auto slope_moments(const Dual<2> height) -> shading::Slope_moments {
    const metal::float2x2 hidden = height.slope_covariance;
    return {height.slope, hidden[0].x + hidden[1].y, float2(hidden[0].x - hidden[1].y, 2.0F * hidden[1].x)};
}

template <typename Content>
[[gnu::always_inline]] static inline auto lit_body(const thread effect_layer_body& body,
    const device metal_light* const lamps,
    const Layer_form form,
    const Shape_contour wall,
    const float plain,
    const float2 point,
    const float pixel,
    const float4 own,
    const Content content) -> Lit_layer {
    constexpr float faint = 0x1p-5F;
    const float3 toward(0.0F, 0.0F, 1.0F);
    const shading::Tangent_plane plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, -1.0F, 0.0F), toward};
    const float smoothed = metal::sqrt(plain);
    const auto backing = with<&effect_layer_backing::distance, &effect_layer_backing::roughness>(body.backing, plain * body.backing.distance, smoothed * body.backing.roughness);
    const auto placed =
        with<&metal_surface_properties::thickness, &metal_surface_properties::thin_wall, &metal_surface_properties::roughness>(body.material, form.depth(), 1.0F, smoothed * body.material.roughness);
    const auto painted = [&](const float4 color) { return float4(metal::mix(color.rgb, own.rgb, own.a), color.a); };
    const auto pictured = [&]() -> metal_surface_properties {
        switch (body.content) {
        case effect_layer_content_beneath:
            return placed;
        case effect_layer_content_color:
            return with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::transmission>(
                placed, painted(placed.base), painted(placed.conductor), painted(placed.transmission));
        case effect_layer_content_emission:
            return with<&metal_surface_properties::emission>(placed, float4(own.a * own.rgb, placed.emission.a));
        }
    };
    const auto material = pictured();
    const shading::Slope_moments moments = slope_moments(form.front);
    const auto surface =
        shading::Lit_surface::facing(material, {.base = moments, .coat = moments}, plane, toward, shading::Glints{point, metal::float2x2(pixel), shading::Flakes::of(body.glints.x, body.glints.y)});
    const auto response = surface.viewed_from(toward, 1.0F);
    const float3 passed = response.lobes.outgoing.passed;
    const float3 diffused = response.lobes.outgoing.downward;
    const bool spreads = material.haze.a > 0.0F || metal::any(diffused > faint);
    const bool clear = body.content == effect_layer_content_beneath && metal::any(passed + diffused > 0.0F);
    const Layer_passage behind = clear ? seen_behind(material, backing, form, wall, point, pixel, spreads, content) : Layer_passage{};
    const float3 facing = slope_normal(form.front.slope);
    const float rim = body.light.surroundings.x * metal::saturate(2.0F - 2.0F * facing.z * facing.z);
    const auto bordering = [&]() __attribute__((always_inline)) {
        const float reach = body.light.surroundings.y;
        const float rough = metal::mix(material.roughness, material.coat_roughness, material.coat.a);
        return content(point + 2.0F * reach * facing.z * facing.xy, metal::float2x2(M_SQRT2_F * rough * rough * reach), 1.0F);
    };
    const float4 border = rim > 0.0F ? rim * bordering() : float4(0.0F);
    const auto beside = [&](const shading::Mirror_lobe lobe) -> shading::Foreground {
        return lobe.diffuse ? shading::Foreground{lobe} : shading::Foreground{lobe, float3(1.0F - border.a), border.rgb};
    };
    const float2 corner = float2(body.light.origin) + point;
    const shading::Surroundings lit{
        shading::Occluded_surroundings{shading::Studio{body.light.room, layer_upright}, beside},
        shading::Lamps<effect_layer_most_lamps, const device metal_light*>{lamps, body.light.lamps},
        float3(corner.x, -corner.y, form.depth() + backing.distance)
    };
    const float3 light = surface.lit(response, shading::backed(lit, toward, behind), body.light.white).radiance;
    const float3 further = backing.brightness * (behind.passed * (1.0F - behind.through.a) * passed + (1.0F - behind.scattered.a) * diffused);
    const float open = metal::saturate(metal::min3(further.r, further.g, further.b));
    const float3 shown = light + likeliest_backdrop * metal::max(further - open, 0.0F);
    return {float4((1.0F - open) * shown, 1.0F - open), open * shown};
}

// --- [OUTLINES]

struct Layer_edge {
    Shape_contour contour;
    float corner;
    Layer_plate plate;
};

[[gnu::always_inline]] static inline auto edge_of(const effect_layer_outline outline, const Site at, const device effect_layer_region* const regions, const uint count) -> Layer_edge {
    constexpr float far_inside = 0x1p20F;
    const float2 extent = at.extent();
    const float2 middle = float2(outline.center) * extent;
    const float2 inverse = 1.0F / metal::max(float2(outline.stretch), FLT_EPSILON);
    const float2 point = middle + (at.position - at.bounds.xy - middle) * inverse;
    const Layer_plate whole{0.5F * extent, 0.5F * extent};
    const auto joined = [&]() -> Layer_edge {
        const auto shape = [&](const uint index, const Shape_contour) {
            const effect_layer_region region = regions[index];
            const float2 half_size = 0.5F * region.rectangle.zw;
            const float2 center = region_middle(region);
            return metal::float3x2(center, half_size, float2(corner_extent(half_size, corner_radius(region.radii, point - center)), 0.0F));
        };
        const auto met = regions_joined(
            with<&Site::position>(at, at.bounds.xy + point), [&](const uint index) { return regions[index]; }, count, Shape_join<metal::float3x2>{outline.flow, metal::float3x2(0.0F)}, shape);
        const metal::float3x2 mixed = met.mixed();
        return {met.contour(), mixed[2].x, {mixed[0], mixed[1]}};
    };
    const auto found = [&]() -> Layer_edge {
        switch (outline.source) {
        case effect_layer_outline_source_bounds:
            return {Shape_contour::of(Rounded_rectangle{0.5F * extent, float4(0.0F), 0.0F}, point - 0.5F * extent), 0.0F, whole};
        case effect_layer_outline_source_regions:
            return joined();
        case effect_layer_outline_source_alpha:
            return count > 0U ? joined() : Layer_edge{{-far_inside, float2(0.0F)}, 0.0F, whole};
        }
    };
    const Layer_edge edge = found();
    return {Shape_contour{edge.contour.distance, edge.contour.slope * inverse, edge.contour.width}.grown(outline.growth), edge.corner, edge.plate};
}

// --- [BODIES]

struct Layer_finished {
    float3 kept = float3(1.0F);
    float3 light = float3(0.0F);
};

struct Unfinished {
    auto shows() const -> bool { return false; }

    auto operator()(const Layer_form, const device metal_light*, const float3) const -> Layer_finished { return {}; }
};

template <typename Layer>
static inline auto is_laid(const Layer) -> bool {
    return true;
}

static inline auto is_laid(const Texture_layer layer) -> bool { return !metal::is_null_texture(layer.texture); }

template <bool Bodied, typename Layer, typename Finish = Unfinished>
[[gnu::always_inline]] static inline auto laid_out(const thread effect_layer_body& body, const Layer_site<Layer> at, const Finish finish = {}) -> Lit_layer {
    const Site site = at.site;
    const float2 origin = site.bounds.xy;
    const float2 point = site.position - origin;
    const float4 under = is_laid(at.layer) ? site.linear(at.center()) : float4(0.0F);
    const float opacity = Bodied ? body.backing.opacity : 0.0F;
    const bool own = body.outline.source == effect_layer_outline_source_alpha;
    const Layer_rows rows = Layer_rows::after(site.payload, body.regions, body.styles, body.lines, body.light.lamps);
    const auto tap = at.clamped_linear();
    const auto sharp = [&](const float2 place) { return tap(origin + place); };
    const auto content = [&](const float2 place, const metal::float2x2 spread, const float lanes) __attribute__((always_inline)) {
        const Site shared = with<&Site::reads>(site, uint(metal::max(float(site.reads) / lanes, 1.0F)));
        const float4 seen = Layer_site<Layer>{shared, at.layer}.soft(origin + place, spread);
        return seen / metal::max(own ? under.a : 1.0F, seen.a);
    };
    const auto read = [&](const effect_layer_relief_source source, const float2 place) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto shown = [&] {
            const float4 color = sharp(place);
            return source == effect_layer_relief_source_alpha ? color.a : luminance(color.rgb);
        };
        return source == effect_layer_relief_source_picture ? float(site.image.sample(linear, place / site.extent()).r) : shown();
    };
    const auto laid = [&]() __attribute__((always_inline)) -> Lit_layer {
        const Layer_edge edge = edge_of(body.outline, site, rows.regions, body.regions);
        const float cover = own ? under.a : edge.contour.area(float2(metal::max(body.outline.feather, site.pixel)));
        const float share = opacity * cover;
        const float4 below = own ? under : cover * under;
        const float4 beneath = (1.0F - opacity) * below;
        const auto made = [&]() __attribute__((always_inline)) -> Lit_layer {
            const effect_layer_backing backing = body.backing;
            const float plain = backing.legibility > 0.0F ? 1.0F - backing.legibility * lettered(backing, point, site.pixel, sharp) : 1.0F;
            const Layer_form raised = formed(body.outline, body.front, body.back, backing.thickness, edge.contour, edge.corner, edge.plate, layer_place(point, site.pixel), read, site.payload);
            const Dual<2> lean(0.0F, float2(body.lean));
            const Layer_form form{flattened(raised.front, plain) + lean, flattened(raised.back, plain) - lean, raised.shown};
            const auto bodied = [&]() __attribute__((always_inline)) {
                return lit_body(body, rows.lamps, form, edge.contour, plain, point, site.pixel, float4(unpremultiply(under).rgb, own ? 1.0F : under.a), content);
            };
            const Lit_layer seen = Bodied && share * form.shown > 0.0F ? bodied() : Lit_layer{};
            const float2 corner = float2(body.light.origin) + point;
            const Layer_finished finished = finish.shows() ? finish(form, rows.lamps, float3(corner.x, -corner.y, form.depth() + backing.distance)) : Layer_finished{};
            const float kept = share * form.shown;
            return {float4(finished.kept, 1.0F) * ((1.0F - opacity * form.shown) * below + kept * seen.matter), kept * finished.kept * seen.light + cover * finished.light};
        };
        const Lit_layer seen = (Bodied && share > 0.0F) || (finish.shows() && cover > 0.0F) ? made() : Lit_layer{beneath, float3(0.0F)};
        const Layer_stack start{own ? float4(0.0F) : under, seen.matter, cover, seen.light};
        const auto adorned = [&]() __attribute__((always_inline)) {
            const float2 corner = float2(body.light.origin) + point;
            const float2 inverse = 1.0F / metal::max(float2(body.outline.stretch), FLT_EPSILON);
            const Styled_shape shape{at, body.outline.source, rows.regions, body.regions, body.outline.flow, float2(body.outline.center) * site.extent(), inverse, body.outline.growth};
            return styled(rows, body.styles, shape, Style_lamps{rows.lamps, body.light.lamps, float3(corner.x, -corner.y, 0.0F), body.light.room}, cover, start).finished();
        };
        return body.styles > 0U ? adorned() : start.finished();
    };
    return opacity > 0.0F || body.styles > 0U || finish.shows() ? laid() : Lit_layer{under, float3(0.0F)};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_body& body, const Layer_site<Layer> at) -> Lit_layer {
    return laid_out<true>(body, at);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_styles& layer, const Layer_site<Layer> at) -> Lit_layer {
    return laid_out<false>(layer.body, at);
}

#endif
