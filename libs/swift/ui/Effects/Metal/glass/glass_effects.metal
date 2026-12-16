#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/glass.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Frost : uint { tapped, pyramid };

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_edged(const Site site, const half4 glass, const float edge) -> half4 { return blend_normal_premul(blend_normal_premul(glass, site.colors[0]), site.colors[1] * half(edge)); }

static inline auto glass_frost(const metal::texture2d<half> pyramid, const float2 texel, const float radius) -> half4 {
    constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
    const float lod = metal::min(metal::log2(metal::max(radius, 1.0F)), float(pyramid.get_num_mip_levels() - 1U));
    const float scale = metal::exp2(lod);
    const float2 inverse = scale / float2(pyramid.get_width(), pyramid.get_height());
    const auto sample = [&](const float2 at) { return pyramid.sample(trilinear, at * inverse, metal::level(lod)); };
    return half4(optical_frost(sample, texel / scale, radius / scale));
}

static inline auto rib_height(const float phase, const shader_rib_profile profile) -> float {
    const float rib = 2.0F * metal::fract(phase) - 1.0F;
    switch (profile) {
    case shader_rib_profile_round:
        return 0.5F + 0.5F * metal::fast::cospi(rib);
    case shader_rib_profile_parabolic:
        return 1.0F - rib * rib;
    case shader_rib_profile_flat:
        return metal::smoothstep(0.0F, 0.19F, 1.0F - metal::abs(rib));
    }
}

// --- [MODELS] --------------------------------------------------------------------------

template <Frost Frosting>
struct Clear_glass {
    shader_clear_glass record;

    auto scattered(const Layer_site at, const half4 refracted, const float2 source) const -> half4 {
        const auto tapped = [&] {
            const float2 reach = float2(0.5F + record.frost * 0.75F, 0.0F);
            const auto ring = [&](const float2 x, const float2 y) { return at.clamped(source + x) + at.clamped(source - x) + at.clamped(source + y) + at.clamped(source - y); };
            const half4 centered = (refracted * 4.0H + ring(reach.xy, reach.yx)) * 0.125H;
            return record.frost >= 2.0F ? (centered * 4.0H + ring(reach.xx, float2(reach.x, -reach.x))) * 0.125H : centered;
        };
        return Frosting == Frost::pyramid ? glass_frost(at.site.image, (source - at.site.bounds.xy) / at.site.pixel, record.frost / at.site.pixel) : tapped();
    }

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at.site;
        const half4 base = at.center();
        const float2 half_size = site.half_size();
        const float2 local = site.centered();
        const auto material = Optical_material(uint(record.material));
        const float distance = sdf_shape_distance(local, half_size, record.radii, record.continuous != 0U);
        const float feather = metal::max(record.feather, site.pixel);
        const float coverage = sdf_aa_fill(distance, feather);
        const auto glass = [&] {
            const float rim = metal::smoothstep(-metal::max(0.5F * metal::min(half_size.x, half_size.y), feather), 0.0F, distance);
            const float3 normal = safe_normalize(float3(-local / metal::max(half_size, 1.0F), 1.0F));
            const float dispersion = record.dispersion * rim;
            const float depth = metal::max(half_size.x, half_size.y) * record.bend * metal::mix(-0.8F, 1.0F, rim) + metal::abs(dispersion);
            const Optical_refraction optics{packed_float3(normal), depth, optical_reference_ior(material, record.index), dispersion, material};
            const float2 source = optical_refraction_position(site.position, optics, optics.base_ior);
            const auto tap = [&](const float2 position) { return at.clamped(position); };
            const half4 refracted = depth != 0.0F && dispersion != 0.0F ? half4(spectral_refraction(tap, site.position, optics)) : tap(source);
            const half4 frosted = record.frost > 0.0F ? metal::mix(refracted, scattered(at, refracted, source), half(metal::saturate(0.32F * record.frost))) : refracted;
            const half4 lit = optical_highlight(
                glass_edged(site, frosted, sdf_aa_stroke(distance, record.rim, site.pixel)), site.colors[1].rgb, dielectric_fresnel(normal.z, optics.base_ior) * rim * record.specular);
            return optical_dither(lit, site.position);
        };
        return coverage > 0.0F ? metal::mix(base, glass(), half(coverage)) : base;
    }
};

struct Liquid_lens {
    shader_liquid_lens record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at.site;
        const half4 base = at.center();
        const float2 local = site.position - site.bounds.xy - record.center * site.bounds.zw;
        const Rounded_lens lens{site.half_size(), record.radius, record.thickness, record.continuous != 0U};
        const Field_contour contour = lens.contour(local);
        const float coverage = sdf_aa_fill(contour.distance, site.pixel);
        const auto glass = [&] {
            const auto material = Optical_material(uint(record.material));
            const Optical_surface surface = convex_lens_surface(lens, contour, site.pixel);
            const float index = optical_reference_ior(material, record.index);
            const auto tap = [&](const float2 position) { return at.clamped(position); };
            const half4 refracted = planar_lens_refraction(tap, site.position, base, surface, {material, index, record.dispersion});
            const float fresnel = dielectric_fresnel(surface.normal.z, index) * record.fresnel;
            const float glow = optical_diagonal_band(local, lens.half_size, float3(record.band, record.radius));
            const half4 edged = glass_edged(site, refracted, metal::saturate(sdf_aa_stroke(contour.distance, 1.5F * site.pixel, site.pixel) * fresnel));
            return optical_highlight(edged, site.colors[1].rgb, glow * fresnel * 0.5F);
        };
        return coverage > 0.0F ? metal::mix(base, glass(), half(coverage)) : base;
    }
};

struct Glass_bevel {
    shader_glass_bevel record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 half_size = at.site.half_size();
        const float2 local = at.site.centered();
        const auto field = [&](const float2 point) { return sdf_continuous_squircle(point, half_size, record.radius); };
        const float dist = field(local);
        const float fill = sdf_aa_fill(dist, at.site.pixel);
        const float stroke = sdf_aa_stroke(dist + record.width * 0.5F, record.width, at.site.pixel);
        const half4 base = at.clamped(at.site.position);
        const auto beveled = [&](const half4 glass) {
            const float2 grad = safe_normalize(float2(field(local + float2(1.0F, 0.0F)), field(local + float2(0.0F, 1.0F))) - dist);
            const float facing = metal::dot(grad, float2(-0.6F, -0.8F));
            return screen_surface(glass, half3(at.site.straight(1U).rgb) * half(stroke * metal::dot(metal::saturate(float2(facing, -facing)), record.strength)));
        };
        const half4 glass = blend_normal_premul(base, at.site.colors[0] * half(fill));
        return fill <= 0.0F ? base : stroke > 0.0F ? beveled(glass) : glass;
    }
};

struct Glass_relief {
    shader_glass_relief record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto alpha = [&](const float2 offset) { return float(at.clamped(at.site.position + offset).a); };
        const float2 shift = record.depth * central_difference(alpha, float2(0.0F), record.smoothness);
        const float spec = metal::saturate(metal::dot(safe_normalize(float3(-shift, 1.0F)), safe_normalize(float3(bearing(record.bearing), 0.7F))));
        const half glint = half(metal::powr(spec, 6.0F) * alpha(float2(0.0F)));
        return screen_surface(at.clamped(at.site.position - shift), at.site.colors[0].rgb * glint);
    }
};

struct Fluted_glass {
    shader_fluted_glass record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 position = at.site.position;
        const float pixel = at.site.pixel;
        const float2 across = bearing(record.bearing);
        const float2 along = float2(-across.y, across.x);
        const float phase = metal::dot(position, across) / record.pitch;
        const float band = metal::max(pixel / record.pitch, 0.002F);
        const float slope = (rib_height(phase + band * 0.5F, record.profile) - rib_height(phase - band * 0.5F, record.profile)) / band;
        const float resolved = 1.0F - metal::smoothstep(0.26F, 0.57F, band);
        const float3 normal = safe_normalize(float3(-across * slope * resolved, 1.0F));
        const auto tap = [&](const float2 point) { return float4(at.clamped(point)); };
        const auto lettered = [&] {
            const float4 first = tap(position + across * pixel);
            const float4 last = tap(position - across * pixel);
            const float edge = metal::fast::length(unpremultiply(first).rgb - unpremultiply(last).rgb) + metal::abs(first.a - last.a);
            return metal::smoothstep(0.06F, 0.44F, edge);
        };
        const float legibility = record.legibility > 0.0F ? 1.0F - record.legibility * lettered() : 1.0F;
        const float2 displaced = optical_refraction_position(position, {packed_float3(normal), record.depth * legibility, record.index, 0.0F, Optical_material::crown}, record.index);
        const float2 smear = along * record.diffusion * legibility;
        const float4 blurred = (2.0F * tap(displaced) + tap(displaced + smear) + tap(displaced - smear)) * 0.25F;
        const float ridge = metal::fast::powr(metal::saturate(1.0F - metal::abs(slope) * 1.3F), 3.0F) * resolved;
        const float rim = record.rim * ridge * fresnel_schlick(normal.z, 0.09F);
        return half4(metal::mix(tap(position), float4(blurred.rgb + metal::max(blurred.a - blurred.rgb, 0.0F) * rim, blurred.a), record.opacity));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template [[host_name("clear_glass")]] [[stitchable]] decltype(layer_effect<Clear_glass<Frost::tapped>>) layer_effect<Clear_glass<Frost::tapped>>;
template [[host_name("image_clear_glass")]] [[kernel]] decltype(image_effect<Clear_glass<Frost::pyramid>>) image_effect<Clear_glass<Frost::pyramid>>;
template [[host_name("liquid_lens")]] [[stitchable]] decltype(layer_effect<Liquid_lens>) layer_effect<Liquid_lens>;
template [[host_name("image_liquid_lens")]] [[kernel]] decltype(image_effect<Liquid_lens>) image_effect<Liquid_lens>;
template [[host_name("glass_bevel")]] [[stitchable]] decltype(layer_effect<Glass_bevel>) layer_effect<Glass_bevel>;
template [[host_name("image_glass_bevel")]] [[kernel]] decltype(image_effect<Glass_bevel>) image_effect<Glass_bevel>;
template [[host_name("glass_relief")]] [[stitchable]] decltype(layer_effect<Glass_relief>) layer_effect<Glass_relief>;
template [[host_name("image_glass_relief")]] [[kernel]] decltype(image_effect<Glass_relief>) image_effect<Glass_relief>;
template [[host_name("fluted_glass")]] [[stitchable]] decltype(layer_effect<Fluted_glass>) layer_effect<Fluted_glass>;
template [[host_name("image_fluted_glass")]] [[kernel]] decltype(image_effect<Fluted_glass>) image_effect<Fluted_glass>;
