#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdbool.h>
#include <stdint.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "forms.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#include "regions.h"
#include "styles.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/tile.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float effect_layer_farthest_exit = 4.0F;
CONSTANT float effect_layer_face_spread = 0.85440037F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_content : uint32_t {
    effect_layer_content_beneath,
    effect_layer_content_color,
    effect_layer_content_emission
} effect_layer_content;

typedef struct SUBJECT(light) effect_layer_light {
    shading_light_studio room MEANING("Room the body mirrors, its sky toward the top of the layer");
    packed_float2 surroundings PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the room a rim takes from the picture around it, and points outward that is read");
    packed_float2 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place of the layer's corner among the lamps, in points right and down");
    float white PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Luminance of white in cd/m2, against which a glowing body is seen") USUAL(80.0F, 200.0F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, effect_layer_most_lamps, "shading_light rows after the record. Their lengths are points, x to the right, y up and z toward the viewer");
#ifdef __METAL_VERSION__
    auto placed(const float2 point, const float height) const -> float3 { return float3(origin.x + point.x, -origin.y - point.y, height); }
#endif
} effect_layer_light;

typedef struct SUBJECT(light) effect_layer_backing {
    float thickness PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points between the back and the face, before its rim, dome and figures") USUAL(0.0F, 64.0F);
    float distance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points of air from the back to what lies behind") USUAL(0.0F, 64.0F);
    float frost PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points around its place from which a frosted body gathers what passes, whatever smoother face it states") USUAL(0.0F, 32.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the back, beside the one the material states for the front") USUAL(0.0F, 0.6F);
    float saturation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the color of what passes") USUAL(0.0F, 2.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light of what passes") USUAL(0.5F, 1.5F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body over the layer, 0 for the layer itself with its styles");
    float legibility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the body flattens and clears where letters or lines lie behind it");
    packed_float2 contrast PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Step between neighboring pixels at which a letter starts and is certain") USUAL(0.0F, 1.0F);
} effect_layer_backing;

typedef struct SUBJECT(light) effect_layer_body {
    shading_surface_properties material MEANING("What the body is made of and how rough its front is, its lengths in points");
    effect_layer_backing backing;
    effect_layer_light light;
    uint32_t tile MEANING("Place of the shading_surface_tile behind all other rows, in bytes from the first row, counted from 1. 0 for an even material");
    effect_layer_outline outline;
    effect_layer_face front;
    effect_layer_face back MEANING("Figures of the back, raised away from the viewer");
    packed_float3 paint COLOR("Color laid into what the body gives back, mirrors and passes, linear Rec.709");
    float painted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that color");
    packed_float2 glints PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Facets on a square point that can flash alone, and the perceptual roughness of each");
    effect_layer_content content
        MEANING("What the picture of the layer is: light from beneath, the color of the body, or light it gives off. Where a coloring picture is clear, the material keeps its own color");
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows after the record");
    uint32_t styles PARAMETER(parameter_unit_one, 0U, effect_layer_most_styles, "effect_layer_style rows after the regions, drawn in order from the bottom up");
    uint32_t lines MEANING("effect_layer_line rows after the styles, before the lamps. The knots of the styles follow the lamps");
    packed_float2 lean PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Slope the whole sheet leans by, right and down, as a card turned in the hand") USUAL(-0.5F, 0.5F);
} effect_layer_body;

typedef struct effect_layer_styles {
    effect_layer_body body MEANING("A layer without a body, whose rows are its regions, styles, lines, lamps and knots");
} effect_layer_styles;

static_assert(sizeof(effect_layer_light) == 84U && alignof(effect_layer_light) == 4U);
static_assert(sizeof(effect_layer_backing) == 40U && alignof(effect_layer_backing) == 4U);
static_assert(alignof(effect_layer_body) == 16U && __builtin_offsetof(effect_layer_body, light) == sizeof(shading_surface_properties) + sizeof(effect_layer_backing));
static_assert(__builtin_offsetof(effect_layer_body, paint) == __builtin_offsetof(effect_layer_body, front) + 2U * sizeof(effect_layer_face)
              && __builtin_offsetof(effect_layer_body, lines) == __builtin_offsetof(effect_layer_body, glints) + 20U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Perceptual roughness both faces of a body of this index need to gather light as far as its frost states") static inline float effect_layer_frosted(
    const effect_layer_backing backing, const float index) {
    const float way = backing.thickness / index + backing.distance;
    const float reach = effect_layer_face_spread * (index - 1.0F) * __builtin_sqrtf(way * way + backing.distance * backing.distance);
    const float alpha = reach > 0.0F ? 0.5F * backing.frost / reach : 0.0F;
    return __builtin_sqrtf(alpha < 1.0F ? alpha : 1.0F);
}

#ifndef __METAL_VERSION__

static inline shading_surface_properties effect_layer_material(const shading_surface_properties material, const float points) {
    shading_surface_properties placed = material;
    placed.transmission_depth *= points;
    placed.thickness *= points;
    placed.coat_thickness *= points;
    placed.subsurface_radius.x *= points;
    placed.subsurface_radius.y *= points;
    placed.subsurface_radius.z *= points;
    return placed;
}

MEANING("Whether what lies under a body is seen through it") static inline bool effect_layer_passes(const shading_surface_properties material, const effect_layer_content content) {
    return content == effect_layer_content_beneath && material.transmission.w * (1.0F - material.conductor.w) + material.subsurface.w > 0.0F;
}

#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_crossing {
    struct Exit {
        float2 offset;
        float passed;
    };

    Layer_form form;
    float distance;
    float index;
    Shape_contour wall;

    auto reach() const -> float { return form.depth() / index + distance; }

    auto operator()(const float density) const -> Exit {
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

    auto spread(const graphics::shading::Microfacets front, const float back_roughness, const float pixel) const -> metal::float2x2 {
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
        const metal::float2x2 facets = graphics::shading::double_crossing * (powers.x * grain + metal::float2x2(powers.y * back * back));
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

    auto operator()(const graphics::shading::Mirror_lobe lobe) const -> float3 {
        const float slope = lobe.slope();
        const float wide = lobe.diffuse ? 1.0F : metal::saturate((slope * slope - narrow) / (1.0F - narrow));
        return metal::mix(passed * through.rgb, scattered.rgb, wide);
    }
};

struct Layer_edge {
    Shape_contour contour;
    float corner;
    Layer_plate plate;
};

struct Unfinished {
    auto shows() const -> bool { return false; }

    auto operator()(const float2, const device shading_light*, const float3) const -> Light_layer { return packed_layer(float4(0.0F)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

template <typename Content>
static inline auto seen_behind(const thread shading_surface_properties& material,
    const effect_layer_backing backing,
    const thread Layer_form& form,
    const Shape_contour wall,
    const float2 point,
    const float pixel,
    const bool spreads,
    const Content& content) -> Layer_passage {
    constexpr float widest = 0.9F;
    const Layer_crossing path{form, backing.distance, metal::max(material.ior, 1.0F), wall};
    const auto straight = path(path.index);
    const auto front = graphics::shading::Microfacets::rough(material.roughness, material.anisotropy);
    const auto spread = path.spread(front, backing.roughness, pixel);
    const auto indices = refractive_index(path.index, material.dispersion);
    const auto bent = [&](const float length) { return path(indices({float4(length), 0.0F}).x).offset; };
    const float smallest = metal::sqrt(metal::max(metal::determinant(spread), pixel * pixel));
    const float lanes = material.dispersion > 0.0F ? metal::ceil(metal::length(bent(shading_spectrum_samples_visible.shortest) - bent(shading_spectrum_samples_visible.longest)) / smallest) : 0.0F;
    const auto split = [&]() {
        const float count = metal::min(lanes, float(shading_spectrum_samples_visible.count));
        return dispersed(uint(count), [&](const float length) __attribute__((always_inline)) { return content(point + bent(length), spread, count); });
    };
    const auto graded = [&](const float4 seen) { return float4(backing.brightness * metal::max(metal::mix(float3(luminance(seen.rgb)), seen.rgb, backing.saturation), 0.0F), seen.a); };
    const auto wide = [&]() { return graded(content(point + straight.offset, metal::float2x2(M_SQRT1_2_F * path.reach()), 1.0F)); };
    const float4 through = graded(lanes > 1.0F ? split() : content(point + straight.offset, spread, 1.0F));
    const float narrow = 4.0F * graphics::shading::crossing_spread(path.index - 1.0F) * (front.mean_variance() + form.front.slope_variance());
    return {through, spreads ? wide() : through, straight.passed, metal::min(narrow, widest)};
}

// --- [LEGIBILITY]

template <typename Content>
static inline auto lettered(const effect_layer_backing backing, const float2 point, const float2 pitch, const Content& content) -> float {
    const auto step = [&](const float2 offset) {
        const float4 first = content(point + offset);
        const float4 last = content(point - offset);
        return metal::length(unpremultiply(first).rgb - unpremultiply(last).rgb) + metal::abs(first.a - last.a);
    };
    const float edge = metal::max(step(float2(pitch.x, 0.0F)), step(float2(0.0F, pitch.y)));
    return backing.contrast.x < backing.contrast.y ? metal::smoothstep(backing.contrast.x, backing.contrast.y, edge) : metal::step(backing.contrast.x, edge);
}

static inline auto flattened(const Dual<2> height, const float share) -> Dual<2> {
    return {height.value, share * height.slope, share * height.curvature, height.variance, share * share * height.slope_covariance};
}

// --- [LIGHT]

template <typename Content>
static inline auto lit_body(const thread effect_layer_body& body,
    const thread shading_surface_properties& worn,
    const device shading_light* const lamps,
    const thread Layer_form& form,
    const Shape_contour wall,
    const float plain,
    const float2 point,
    const float2 pitch,
    const float4 own,
    const Content& content) -> Lit_layer {
    constexpr float faint = 0x1p-5F;
    const float3 toward(0.0F, 0.0F, 1.0F);
    const graphics::shading::Tangent_plane plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, -1.0F, 0.0F), toward};
    const float smoothed = metal::sqrt(plain);
    const float frosted = effect_layer_frosted(body.backing, body.material.ior);
    const auto backing = with<&effect_layer_backing::distance, &effect_layer_backing::roughness>(body.backing, plain * body.backing.distance, smoothed * metal::max(body.backing.roughness, frosted));
    const float coverage = metal::select(0.0F, own.a, body.content == effect_layer_content_color);
    const auto painted = [&](const float4 color) {
        const float3 base = metal::mix(color.rgb, float3(body.paint), body.painted);
        return float4(metal::mix(base, own.rgb, coverage), color.a);
    };
    const float3 emission = metal::select(worn.emission.rgb, own.a * own.rgb, bool3(body.content == effect_layer_content_emission));
    const auto placed = with<&shading_surface_properties::thickness, &shading_surface_properties::thin_wall, &shading_surface_properties::roughness>(
        worn, form.depth(), 1.0F, smoothed * metal::max(worn.roughness, frosted));
    const auto material = with<&shading_surface_properties::base, &shading_surface_properties::conductor, &shading_surface_properties::transmission, &shading_surface_properties::emission>(
        placed, painted(worn.base), painted(worn.conductor), painted(worn.transmission), float4(emission, worn.emission.a));
    const metal::float2x2 hidden = form.front.slope_covariance;
    const graphics::shading::Slope_moments moments{form.front.slope, hidden[0].x + hidden[1].y, float2(hidden[0].x - hidden[1].y, 2.0F * hidden[1].x)};
    const auto surface = graphics::shading::Lit_surface::facing(
        material, {.base = moments, .coat = moments}, plane, toward, graphics::shading::Glints{point, Dual<2>::diagonal(pitch), graphics::shading::Flakes::of(body.glints.x, body.glints.y)});
    const auto response = surface.viewed_from(toward, 1.0F);
    const float3 passed = response.lobes.outgoing.passed;
    const float3 diffused = response.lobes.outgoing.downward;
    const bool spreads = material.haze.a > 0.0F || metal::any(diffused > faint);
    const bool clear = body.content == effect_layer_content_beneath && metal::any(passed + diffused > 0.0F);
    const Layer_passage behind = clear ? seen_behind(material, backing, form, wall, point, metal::max(pitch.x, pitch.y), spreads, content) : Layer_passage{};
    const float3 facing = slope_normal(form.front.slope);
    const float rim = body.light.surroundings.x * metal::saturate(2.0F - 2.0F * facing.z * facing.z);
    const auto bordering = [&]() __attribute__((always_inline)) {
        const float reach = body.light.surroundings.y;
        const float rough = metal::mix(material.roughness, material.coat_roughness, material.coat.a);
        return content(point + 2.0F * reach * facing.z * facing.xy, metal::float2x2(M_SQRT2_F * rough * rough * reach), 1.0F);
    };
    const float4 border = rim > 0.0F ? rim * bordering() : float4(0.0F);
    const auto beside = [&](const graphics::shading::Mirror_lobe lobe) -> graphics::shading::Foreground {
        return lobe.diffuse ? graphics::shading::Foreground{lobe} : graphics::shading::Foreground{lobe, float3(1.0F - border.a), border.rgb};
    };
    const graphics::shading::Surroundings lit{
        graphics::shading::Occluded_surroundings{graphics::shading::Studio{body.light.room, layer_upright}, beside},
        graphics::shading::Lamps<effect_layer_most_lamps, const device shading_light*>{lamps, body.light.lamps},
        body.light.placed(point, form.depth() + backing.distance)
    };
    const float3 light = surface.lit(response, graphics::shading::backed(lit, toward, behind), body.light.white).radiance;
    const float3 further = backing.brightness * (behind.passed * (1.0F - behind.through.a) * passed + (1.0F - behind.scattered.a) * diffused);
    const float open = metal::saturate(metal::min3(further.r, further.g, further.b));
    const float3 shown = light + likeliest_backdrop * metal::max(further - open, 0.0F);
    return {float4((1.0F - open) * shown, 1.0F - open), open * shown};
}

// --- [OUTLINES]

template <bool Bodied>
static inline auto edge_of(const Layer_outline outline, const thread Site& at) -> Layer_edge {
    constexpr float far_inside = 0x1p20F;
    const Site moved = outline.unstretched(at);
    const auto joined = [&]() -> Layer_edge {
        const auto met = outline.joined<metal::float3x2>(moved, [&](const uint, const thread effect_layer_region& region, const Shape_contour) {
            const float2 half_size = 0.5F * region.rectangle.zw;
            const float2 center = region_middle(region.rectangle);
            return metal::float3x2(center, half_size, float2(corner_extent(half_size, corner_radius(region.radii, moved.local() - center)), 0.0F));
        });
        const metal::float3x2 mixed = met.shape.mixed();
        return {outline.stretched(met.shape.contour()), mixed[2].x, {mixed[0], mixed[1]}};
    };
    const auto whole = [&]() -> Layer_edge {
        return {outline.measured() ? outline.stretched(outline.traced(moved).contour) : Shape_contour{-far_inside, float2(0.0F)}, 0.0F, {at.half_size(), at.half_size()}};
    };
    return !Bodied || outline.source == effect_layer_outline_source_bounds || !outline.measured() ? whole() : joined();
}

// --- [BODIES]

template <bool Bodied, bool Clipped = false, typename Layer, typename Finish = Unfinished>
static inline auto laid_out(const thread effect_layer_body& body, const thread Layer_site<Layer>& source, const Finish& finish = {}) -> Lit_layer {
    const bool present = source.layer.present();
    const float opacity = Bodied ? body.backing.opacity : 0.0F;
    const bool own = body.outline.source == effect_layer_outline_source_alpha;
    const bool decorated = opacity > 0.0F || body.styles > 0U || finish.shows();
    const Layer_rows rows = Layer_rows::after(source.site.payload, body.regions, body.styles, body.lines, body.light.lamps);
    const Layer_outline outline = body.outline.over(rows.regions, body.regions, source.site.extent());
    const Layer_edge edge = decorated || (Clipped && present) ? edge_of<Bodied>(outline, source.site) : Layer_edge{};
    const auto placed = [&]() __attribute__((always_inline)) {
        if constexpr (Clipped) {
            const float share = present ? edge.contour.area(source.site.pitch) : 0.0F;
            return layered(source.site, with<&Texture_layer::share>(source.layer, share));
        } else {
            return source;
        }
    };
    const auto at = placed();
    const thread Site& site = at.site;
    const float2 origin = site.bounds.xy;
    const float2 point = site.local();
    const float4 under = present ? site.linear(at.center()) : float4(0.0F);
    const auto tap = at.clamped_linear();
    const auto sharp = [&](const float2 place) { return tap(origin + place); };
    const auto content = [&](const float2 place, const metal::float2x2 spread, const float lanes) __attribute__((noinline)) {
        const Site shared = with<&Site::reads>(site, uint(metal::max(float(site.reads) / lanes, 1.0F)));
        const float4 seen = Layer_site<Layer>{shared, at.layer}.soft(origin + place, spread);
        return seen / metal::max(own ? under.a : 1.0F, seen.a);
    };
    const auto read = [&](const effect_layer_relief_source relief, const float2 place) {
        const auto shown = [&] {
            const float4 color = sharp(place);
            return relief == effect_layer_relief_source_alpha ? color.a : luminance(color.rgb);
        };
        return relief == effect_layer_relief_source_picture ? site.image.sample(place / site.extent()).r : shown();
    };
    const auto laid = [&]() -> Lit_layer {
        const float cover = own ? under.a : edge.contour.area(metal::max(float2(body.outline.feather), site.pitch));
        const float share = opacity * cover;
        const float4 below = own ? under : cover * under;
        const float4 beneath = (1.0F - opacity) * below;
        const auto made = [&]() -> Lit_layer {
            const effect_layer_backing backing = body.backing;
            const float plain = backing.legibility > 0.0F ? 1.0F - backing.legibility * lettered(backing, point, site.pitch, sharp) : 1.0F;
            const Layer_form raised = formed(body.outline, body.front, body.back, backing.thickness, edge.contour, edge.corner, edge.plate, layer_place(point, site.pitch), read, site.payload);
            const auto varied = [&]() __attribute__((always_inline)) { return tiled(body.material, reinterpret_cast<const device shading_surface_tile*>(site.payload + body.tile - 1U), point); };
            const Tiled_surface worn = body.tile != 0U ? varied() : Tiled_surface{body.material, float2(0.0F)};
            const Dual<2> lean(0.0F, float2(body.lean));
            const Layer_form form{flattened(raised.front + Dual<2>(0.0F, worn.slope), plain) + lean, flattened(raised.back, plain) - lean, raised.shown};
            const auto bodied = [&]() {
                return lit_body(body, worn.surface, rows.lamps, form, edge.contour, plain, point, site.pitch, float4(unpremultiply(under).rgb, own ? 1.0F : under.a), content);
            };
            const float kept = share * form.shown;
            const Lit_layer seen = Bodied && kept > 0.0F ? bodied() : Lit_layer{};
            const Light_layer coat = finish.shows() ? finish(form.front.slope, rows.lamps, body.light.placed(point, form.depth() + backing.distance)) : packed_layer(float4(0.0F));
            const float4 matter = (1.0F - opacity * form.shown) * below + kept * seen.matter;
            return {float4(coat.transmission.rgb * matter.rgb, matter.a), kept * coat.transmission.rgb * seen.light + cover * coat.emission};
        };
        const Lit_layer seen = (Bodied && share > 0.0F) || (finish.shows() && cover > 0.0F) ? made() : Lit_layer{beneath, float3(0.0F)};
        const Layer_stack start{own ? float4(0.0F) : under, seen.matter, cover, seen.light};
        const auto adorned = [&]() {
            const Style_lamps lamps{rows.lamps, body.light.lamps, body.light.placed(point, 0.0F), body.light.room};
            return styled(rows, body.styles, Styled_shape<Layer, Clipped>{at, outline}, lamps, cover, start).finished();
        };
        return body.styles > 0U ? adorned() : start.finished();
    };
    return decorated ? laid() : Lit_layer{under, float3(0.0F)};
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
