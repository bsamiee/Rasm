#include "graphics/effects/effect.h"
#include "graphics/effects/glass.h"
#include "graphics/effects/interface.h"
#include "graphics/imaging/warping/displacements.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Content>
struct Glazing {
    Glass_form form;
    Content content;
    float gain = 1.0F;
    float streak = 0.0F;
};

template <typename Content, typename... Light>
Glazing(Glass_form, Content, Light...) -> Glazing<Content>;

struct Drop_hit {
    packed_float2 site;
    float size;
    float gain;
    float cover;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENT]

template <typename Layer>
[[gnu::always_inline]] static inline auto frosted(const Layer_site<Layer> at, const float radius) {
    return [at, radius, tap = at.clamped_linear()](const float2 position) __attribute__((always_inline)) -> float4 {
        const metal::texture2d<half> image = at.site.image;
        const auto pyramid = [&] {
            constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
            const float level = metal::min(metal::log2(metal::max(radius / at.site.pixel, 1.0F)), float(image.get_num_mip_levels() - 1U));
            const float2 size = float2(texture_extent(image, uint(metal::ceil(level))));
            const auto read = [&](const float2 texel, const float weight) { return float4(image.sample(trilinear, texel / size, metal::level(level))) * weight; };
            const float4 color = cubic_bspline_taps(read, (position - at.site.bounds.xy) / at.site.extent() * size - 0.5F, bool2(true));
            return float4(gamut_decoded(color.rgb, at.site.encoding), color.a);
        };
        const bool filtered = !metal::is_null_texture(image) && image.get_num_mip_levels() > 1U;
        return radius <= 0.0F ? tap(position) : filtered ? pyramid() : at.soft(position, metal::float2x2(0.5F * radius));
    };
}

// --- [PANELS]

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_glass_panel record, const Layer_site<Layer> at) {
    const Site site = at;
    const float2 half_size = site.half_size();
    const float2 local = site.position - site.bounds.xy - float2(record.center) * site.bounds.zw;
    const float radius = corner_radius(float4(record.radii), local);
    const float bezel = metal::max(record.bezel.x, record.bezel.y * corner_extent(half_size, radius));
    const Glass_form form =
        beveled(Shape_contour::of(Rounded_rectangle{half_size, float4(record.radii), float(record.continuous != 0U)}, local), bezel, record.glass.thickness, site.pixel, record.feather);
    const float streak = record.band.y > 0.0F ? optical_diagonal_band(local, half_size, float3(float2(record.band), radius)) : 0.0F;
    return Glazing{form.joined(domed(local, half_size, record.dome)), frosted(at, record.glass.frost), 1.0F, streak};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_glass_relief record, const Layer_site<Layer> at) {
    const Site site = at;
    const auto level = [&](const float2 point) {
        const auto color = [&] { return at.clamped(point); };
        return record.from_alpha != 0U ? float(color().a) : covered(record.field, with<&Site::position>(site, point), color);
    };
    const float2 slope = relief_slope(level, site.position, record.smoothness) * (record.glass.thickness / (relief_slope_gain * record.smoothness));
    const Lens_surface surface{safe_normalize(float3(-slope, 1.0F)), record.glass.thickness * level(site.position)};
    return Glazing{Glass_form{-FLT_MAX, float2(0.0F), surface, 0.0F, 1.0F}, frosted(at, record.glass.frost)};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_fluted_glass record, const Layer_site<Layer> at) {
    const Site site = at;
    const float2 across = float2(record.across);
    const float2 along = float2(-across.y, across.x);
    const auto tap = at.clamped_linear();
    const auto lettered = [&] {
        const float4 first = tap(site.position + across * site.pixel);
        const float4 last = tap(site.position - across * site.pixel);
        const float edge = metal::length(unpremultiply(first).rgb - unpremultiply(last).rgb) + metal::abs(first.a - last.a);
        return record.contrast.x < record.contrast.y ? metal::smoothstep(record.contrast.x, record.contrast.y, edge) : metal::step(record.contrast.x, edge);
    };
    const float shaped = record.legibility > 0.0F ? 1.0F - record.legibility * lettered() : 1.0F;
    const float footprint = site.pixel * metal::dot(metal::abs(across), float2(1.0F)) / record.pitch;
    const float phase = metal::fract(metal::dot(site.position - site.bounds.xy, across) / record.pitch + record.phase);
    const float3 rib = rib_footprint(record, phase, footprint);
    const float steepness = shaped * record.glass.thickness / record.pitch;
    const float hidden = rib.z * steepness * steepness;
    const Lens_surface surface{safe_normalize(float3(-across * rib.x * steepness, 1.0F)), shaped * record.glass.thickness * rib.y};
    const float2 smear = along * record.glass.frost * shaped;
    const auto stray = Glass_ray::through(safe_normalize(float3(metal::sqrt(hidden), 0.0F, 1.0F)), record.glass.lens.reference());
    const float strayed = stray.offset(surface.height, record.glass.lift).x;
    const float2 cross = across * metal::length(float2(record.glass.frost * record.cross_blur * shaped, strayed));
    const float shade = metal::mix(record.valley, 1.0F, rib.y);
    const auto content = [=](const float2 position) {
        const auto pair = [&](const float2 offset) { return tap(position + offset) + tap(position - offset); };
        const float4 blurred = record.glass.frost > 0.0F || hidden > 0.0F ? 0.25F * tap(position) + 0.25F * pair(smear) + 0.125F * pair(cross) : tap(position);
        return float4(blurred.rgb * shade, blurred.a);
    };
    return Glazing{Glass_form{-FLT_MAX, float2(0.0F), surface, hidden, 1.0F}, content};
}

// --- [LIQUIDS]

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_organic_glass record, const Layer_site<Layer> at) {
    const Site site = at;
    const float2 half_size = site.half_size();
    const float2 local = site.centered();
    const Rounded_rectangle panel{half_size * record.footprint, float4(record.corner * metal::min(half_size.x, half_size.y)), 1.0F};
    const Shape_contour droplet = Shape_contour::around(local - float2(record.center), record.droplet);
    const Shape_contour merged = Shape_join<float>{record.smoothness, 0.0F}.joined(Shape_contour::of(panel, local), 0.0F).joined(droplet, 0.0F).contour();
    return Glazing{beveled({merged.distance, safe_normalize(merged.slope)}, record.droplet, record.glass.thickness, site.pixel), frosted(at, record.glass.frost)};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_liquid_drops record, const Layer_site<Layer> at) {
    const Site site = at;
    const float2 local = site.centered();
    const auto turn = rotation(record.phase.x + math_tau / float(record.count));
    const auto kept = [&](const uint index, const float2 center) {
        const float2 position = site.bounds.xy + 0.5F * site.bounds.zw + center;
        const float draw = unit_draws(pcg(uint3(index, record.seed, 0U))).x;
        return draw < varied(record.density, with<&Site::position>(site, position), [&] { return at.clamped(position); });
    };

    struct Orbit {
        Shape_join<float> drops;
        float2 heading;
    };

    const auto merged = [&](const uint index, const Orbit held) -> Orbit {
        const float2 center = held.heading * record.orbit;
        const Shape_contour drop = Shape_contour::around(local - center, record.radius);
        return {drop.distance <= record.smoothness + site.pixel && kept(index, center) ? held.drops.joined(drop, 0.0F) : held.drops, turn * held.heading};
    };
    const Shape_contour drops = fold(Steps<shader_most_glass_drops>(record.count), Orbit{{record.smoothness, 0.0F, FLT_MAX}, bearing(record.phase.y)}, merged).drops.contour();
    return Glazing{beveled({drops.distance, safe_normalize(drops.slope)}, record.radius, record.glass.thickness, site.pixel), frosted(at, record.glass.frost)};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_glass_drops record, const Layer_site<Layer> at) {
    const Site site = at;
    const float side = metal::min(site.extent().x, site.extent().y);
    const float pixel = site.pixel / side;
    const float2 point = site.centered() / side;
    const auto read = scatter_reader(record.drops, site, [&](const float2 position) __attribute__((always_inline)) { return at.clamped(position); });
    const auto reach = [](const float radius, const float, const Scatter_lattice lattice) { return metal::min(radius, 2.0F * lattice.cell); };
    const Drop_hit found = scatter_fold(
        record.drops.elements, point, reach, pixel, read, Drop_hit{}, [&](const Drop_hit held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) {
            const float cover = scatter_disc(drop, offset, record.softness, pixel) * drop.share;
            return cover > held.cover ? Drop_hit{packed_float2(drop.site), drop.size, drop.gain, cover} : held;
        });
    const float2 radial = (point - float2(found.site)) / metal::max(found.size, pixel);
    const float radius = metal::length(radial);
    const float dome = metal::sqrt(metal::saturate(1.0F - radius * radius));
    const Lens_surface surface{safe_normalize(float3(record.glass.thickness * radial, metal::max(dome, FLT_EPSILON))), found.size * side * record.glass.thickness * dome};
    return Glazing{Glass_form{(radius - 1.0F) * found.size * side, safe_normalize(radial), surface, 0.0F, found.cover}, frosted(at, record.glass.frost), found.gain};
}

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_jelly record, const Layer_site<Layer> at) {
    const Site site = at;
    const float2 inverse_stretch = 1.0F / (1.0F + record.squash * float2(1.0F, -0.5F));
    const float2 local = site.centered();
    const float2 extent = site.half_size() * record.footprint;
    const float reach = metal::min(extent.x, extent.y);
    const Shape_contour shape = Shape_contour::of(Rounded_rectangle{extent, float4(reach), 1.0F}, local * inverse_stretch);
    const float2 slope = shape.slope * inverse_stretch;
    const float steepness = metal::max(metal::length(slope), FLT_EPSILON);
    const Glass_form form = beveled({shape.distance / steepness - record.edge, slope / steepness}, reach + record.edge, record.glass.thickness, site.pixel);
    const float2 phase = local * record.frequency + float2(record.phase);
    const float2 sine = metal::sin(phase);
    const float2 cosine = metal::cos(phase);
    const float swell = record.swell * record.glass.thickness;
    const float2 rise = swell * record.frequency * float2(cosine.x * cosine.y, -sine.x * sine.y);
    return Glazing{form.joined({safe_normalize(float3(-rise, 1.0F)), swell * sine.x * cosine.y}), frosted(at, record.glass.frost)};
}

// --- [EFFECTS]

template <typename Record>
struct Glazed {
    Record record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const shader_glass held = record.glass;
        const auto pane = glazing(record, at);
        const float share = pane.form.coverage * held.opacity;
        const float shadow = held.shadow > 0.0F ? held.opacity * blurred_coverage(pane.form.distance, held.shadow) * (1.0F - pane.form.coverage) : 0.0F;
        const auto glazed = [&]() __attribute__((always_inline)) {
            const Glass glass{
                held, {held.room, site.items<shader_finish_light>()}, collected([&](const uint name) { return site.linear(site.colors[name]); }, metal::make_integer_sequence<uint, glass_ink_count>{})
            };
            const float4 ground = site.linear(at.center());
            const float4 shade = glass.inks[shader_glass_ink_shadow];
            const float3 tint = float3(held.transmittance) / metal::max(metal::max3(held.transmittance.x, held.transmittance.y, held.transmittance.z), FLT_MIN);
            const float4 under(ground.rgb * (1.0F - shadow * (1.0F - (1.0F - shade.a) * tint)) + shadow * shade.rgb, metal::mix(ground.a, 1.0F, shadow * shade.a));
            const auto seen = [&]() __attribute__((always_inline)) -> Lit_matter {
                const Lit_matter through = glass(pane.form, site.position, site.pixel, pane.content);
                const float3 streak = pane.streak * glass.illumination.mirrored(pane.form.surface.normal.z, held.lens.reference()) * glass.inks[shader_glass_ink_rim].rgb;
                return {metal::mix(under, through.matter, share), share * (pane.gain * through.light + streak)};
            };
            const Lit_matter drawn = share > 0.0F ? seen() : Lit_matter{under, float3(0.0F)};
            return lit_matter(site.encoding, drawn.matter, drawn.light);
        };
        return share > 0.0F || shadow > 0.0F ? glazed() : at.center();
    }
};

struct Caustics {
    shader_caustics record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float2 raw = at.site.centered();
        const float frequency = metal::max(metal::sqrt(metal::length_squared(record.across) + metal::length_squared(record.down)), FLT_MIN);
        const auto warped = [&] {
            const float2 tide(metal::cospi(record.phase.x), metal::sinpi(record.phase.y));
            const float2 place = 0.5F * raw * frequency + 0.25F * tide;
            return raw + float2(gradient_noise(place, branch(record.seed, 0U)), gradient_noise(place, branch(record.seed, 1U))) * (record.turbulence / frequency);
        };
        const auto lit = [&] {
            const float2 point = record.turbulence > 0.0F ? warped() : raw;
            const float4 band = sinc(0.5F * at.site.pixel * record.across) * sinc(0.5F * at.site.pixel * record.down);
            const float4 phase = record.across * point.x + record.down * point.y + record.phase;
            const float4 slopes = record.distance * band * metal::sinpi(phase);
            const metal::float3x4 bends(record.across * record.across, record.down * record.down, record.across * record.down);
            const auto focus = [&](const float shift) {
                const float3 curvature = (M_PI_F * record.focusing) * ((record.distance * band * metal::cospi(phase + shift)) * bends);
                return 1.0F / metal::max((1.0F + curvature.x) * (1.0F + curvature.y) - curvature.z * curvature.z, FLT_EPSILON);
            };
            const float3 focused = record.dispersion != 0.0F ? float3(focus(-record.dispersion), focus(0.0F), focus(record.dispersion)) : float3(focus(0.0F));
            const float4 seen = at.clamped_linear()(at.site.position + float2(metal::dot(record.across, slopes), metal::dot(record.down, slopes)));
            return at.site.shown(float4(seen.rgb * metal::fma(focused - 1.0F, at.site.linear(at.site.colors[0]).rgb, 1.0F), seen.a));
        };
        return metal::any(record.distance > 0.0F) ? lit() : at.center();
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("glass_panel", Glazed<shader_glass_panel>);
INSTANTIATE_NAMED_EFFECT("image_glass_panel", Glazed<shader_glass_panel>);
INSTANTIATE_NAMED_VIEW("glass_relief", Glazed<shader_glass_relief>);
INSTANTIATE_NAMED_EFFECT("image_glass_relief", Glazed<shader_glass_relief>);
INSTANTIATE_NAMED_VIEW("fluted_glass", Glazed<shader_fluted_glass>);
INSTANTIATE_NAMED_EFFECT("image_fluted_glass", Glazed<shader_fluted_glass>);
INSTANTIATE_NAMED_VIEW("organic_glass", Glazed<shader_organic_glass>);
INSTANTIATE_NAMED_EFFECT("image_organic_glass", Glazed<shader_organic_glass>);
INSTANTIATE_NAMED_VIEW("liquid_drops", Glazed<shader_liquid_drops>);
INSTANTIATE_NAMED_EFFECT("image_liquid_drops", Glazed<shader_liquid_drops>);
INSTANTIATE_NAMED_VIEW("glass_drops", Glazed<shader_glass_drops>);
INSTANTIATE_NAMED_EFFECT("image_glass_drops", Glazed<shader_glass_drops>);
INSTANTIATE_NAMED_VIEW("jelly", Glazed<shader_jelly>);
INSTANTIATE_NAMED_EFFECT("image_jelly", Glazed<shader_jelly>);
INSTANTIATE_NAMED_VIEW("caustics", Caustics);
INSTANTIATE_NAMED_EFFECT("image_caustics", Caustics);
