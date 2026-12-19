#include "glass.h"
#include "graphics/imaging/optics/warping.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_edged(const Site at, const float4 through, const float4 transmission, const float3 edge) -> float4 {
    const float3 dense = through.rgb * metal::mix(float3(1.0F), transmission.rgb, metal::saturate(edge.z));
    const float4 body = blend_normal_premul(float4(dense, through.a), at.linear(at.colors[0]));
    const float4 shadowed = blend_normal_premul(body, at.linear(at.colors[2]) * (transmission.w * metal::saturate(edge.y)));
    return blend_normal_premul(shadowed, at.linear(at.colors[1]) * edge.x);
}

static inline auto glass_frost(const Site at, const float2 texel, const float radius) -> float4 {
    constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
    const float lod = metal::min(metal::fast::log2(metal::max(radius, 1.0F)), float(at.image.get_num_mip_levels() - 1U));
    const float4 color = float4(at.image.sample(trilinear, texel / float2(at.image.get_width(), at.image.get_height()), metal::level(lod)));
    return wide_gamut(at.encoding) ? float4(display_p3_to_srgb * color.rgb, color.a) : color;
}

static inline auto rib_section(const float phase, const shader_rib_profile profile, const float shoulder) -> float3 {
    const float cycle = metal::floor(phase);
    const float along = phase - cycle;
    switch (profile) {
    case shader_rib_profile_round: {
        const float turn = 2.0F * along;
        const float area = 0.5F * phase - metal::fast::sinpi(turn) / (4.0F * M_PI_F);
        return float3(0.5F - 0.5F * metal::fast::cospi(turn), area, 0.5F);
    }
    case shader_rib_profile_parabolic:
        return float3(4.0F * along * (1.0F - along), (2.0F / 3.0F) * cycle + along * along * (2.0F - (4.0F / 3.0F) * along), 2.0F / 3.0F);
    case shader_rib_profile_flat: {
        const float width = shoulder * 0.5F;
        const float2 sides = metal::saturate(float2(along, 1.0F - along) / metal::max(width, FLT_MIN));
        const float2 deficit = sides - sides * sides * sides * (1.0F - 0.5F * sides);
        const float height = width > 0.0F ? metal::smoothstep(0.0F, 1.0F, metal::min(sides.x, sides.y)) : 1.0F;
        const float mean = 1.0F - width;
        return float3(height, cycle * mean + along - width * (deficit.x + 0.5F - deficit.y), mean);
    }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct Clear_glass {
    shader_clear_glass record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at.site;
        const half4 base = at.center();
        const float2 half_size = site.half_size();
        const float2 local = site.centered();
        const float distance = sdf_shape_distance(local, half_size, record.radii, record.continuous != 0U);
        const float feather = metal::max(record.feather, site.pixel);
        const float coverage = sdf_aa_fill(distance, feather);
        const auto glass = [&] {
            const float rim = metal::smoothstep(-metal::max(0.5F * metal::min(half_size.x, half_size.y), feather), 0.0F, distance);
            const float3 normal = glass_dome(local, half_size, record.dome).normal;
            const float dispersion = record.dispersion * rim;
            const float depth = metal::max(half_size.x, half_size.y) * record.bend * metal::mix(-0.8F, 1.0F, rim) + metal::abs(dispersion);
            const float index = optical_reference_ior(record.material, record.index);
            const Optical_refraction optics{packed_float3(normal), depth, index, dispersion, record.material};
            const auto tap = at.clamped_linear();
            const float2 source = optical_refraction_position(site.position, optics, index);
            const float4 refracted = dispersion != 0.0F && depth != 0.0F ? spectral_refraction(tap, site.position, optics) : tap(source);
            const auto frosted = [&] {
                const float2 radius = float2(0.5F * site.pixel + record.frost * 0.75F, 0.0F);
                const auto ring = [&] { return tap(source + radius.xy) + tap(source - radius.xy) + tap(source + radius.yx) + tap(source - radius.yx); };
                const bool pyramid = !metal::is_null_texture(site.image) && site.image.get_num_mip_levels() > 1U;
                return pyramid ? glass_frost(site, (source - site.bounds.xy) / site.pixel, record.frost / site.pixel) : (refracted * 4.0F + ring()) * 0.125F;
            };
            const float4 diffuse = record.frost > 0.0F ? metal::mix(refracted, frosted(), metal::saturate(0.32F * record.frost / site.pixel)) : refracted;
            const float stroke = sdf_aa_stroke(distance, metal::max(record.rim, site.pixel), site.pixel);
            const float rim_align = metal::dot(safe_normalize(local), record.lighting.edge);
            const float highlight_edge = stroke * (0.45F + 0.55F * metal::saturate(rim_align));
            const float shadow_edge = stroke * (0.14F + 0.28F * metal::saturate(-rim_align));
            const float thickness = 0.12F + 0.52F * rim * rim + (record.frost > 0.0F ? 0.16F : 0.0F);
            const float4 edged = glass_edged(site, diffuse, record.transmission, float3(highlight_edge, shadow_edge, thickness));
            const float fresnel = dielectric_fresnel(normal.z, index) * record.specular;
            return site.shown(metal::mix(site.linear(base), glass_reflected(site, edged, normal, record.lighting, fresnel), coverage));
        };
        return coverage > 0.0F ? glass() : base;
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
            const Optical_surface shoulder = convex_lens_surface(lens, contour, site.pixel);
            const Optical_surface dome = glass_dome(local, lens.half_size, record.dome);
            const Optical_surface surface{safe_normalize(float3(shoulder.normal.xy / shoulder.normal.z + dome.normal.xy / dome.normal.z, 1.0F)), shoulder.height + dome.height};
            const float index = optical_reference_ior(record.material, record.index);
            const float4 original = site.linear(base);
            const auto tap = at.clamped_linear();
            const float4 refracted = float4(planar_lens_refraction(tap, site.position, half4(original), surface, {record.material, index, record.dispersion}));
            const float edge = sdf_aa_stroke(contour.distance, 1.5F * site.pixel, site.pixel);
            const float glow = optical_diagonal_band(local, lens.half_size, float3(record.band, record.radius));
            const float fresnel = dielectric_fresnel(surface.normal.z, index) * record.fresnel;
            const float align = metal::dot(contour.slope, record.lighting.edge);
            const float grazing = metal::saturate(1.0F - surface.normal.z);
            const float4 edged = glass_edged(site,
                refracted,
                record.transmission,
                float3(metal::saturate(edge * (0.4F + 0.6F * fresnel + 0.35F * metal::saturate(align))), edge * (0.16F + 0.34F * metal::saturate(-align)), 0.18F + 0.65F * grazing));
            const float4 band = blend_normal_premul(edged, site.linear(site.colors[1]) * metal::saturate(glow * fresnel));
            const float4 lit = glass_reflected(site, band, surface.normal, record.lighting, fresnel);
            return site.shown(metal::mix(original, lit, coverage));
        };
        return coverage > 0.0F ? glass() : base;
    }
};

struct Glass_bevel {
    shader_glass_bevel record;

    auto operator()(const Layer_site at) const -> half4 {
        const Field_contour contour = sdf_shape_contour(at.site.centered(), at.site.half_size(), record.radius, true);
        const float fill = sdf_aa_fill(contour.distance, at.site.pixel);
        const float stroke = sdf_aa_stroke(contour.distance + record.width * 0.5F, record.width, at.site.pixel);
        const half4 base = at.center();
        const auto beveled = [&] {
            const float2 dots = float2(metal::dot(contour.slope, record.direction.xy), metal::dot(contour.slope, record.direction.zw));
            const float2 lit_bevel = metal::saturate(dots) * record.strength * stroke;
            const float dark_bevel = metal::dot(metal::saturate(-dots), record.strength);
            const float inner = sdf_aa_stroke(contour.distance + record.width, at.site.pixel, at.site.pixel);
            const float4 glass = blend_normal_premul(at.site.linear(base), at.site.linear(at.site.colors[0]) * fill);
            const float4 shaded = blend_normal_premul(glass, at.site.linear(at.site.colors[2]) * metal::saturate(stroke * dark_bevel * 0.42F + inner * 0.12F));
            const float4 reflected = lit_bevel.x * at.site.linear(at.site.colors[3]) + lit_bevel.y * at.site.linear(at.site.colors[4]);
            const float4 highlight = at.site.linear(at.site.colors[1]) * reflected / metal::max(1.0F, lit_bevel.x + lit_bevel.y);
            return at.site.shown(blend_normal_premul(shaded, highlight));
        };
        return fill > 0.0F ? beveled() : base;
    }
};

struct Glass_relief {
    shader_glass_relief record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto height = [&](const float2 point) {
            const auto color = [&] { return at.clamped(point); };
            const Coverage_place place{at.site.bounds, point, at.site.pixel, at.site.encoding, at.site.image};
            return record.from_alpha != 0U ? float(color().a) : covered(record.field, place, color);
        };
        const float2 position = at.site.position;
        const float2 slope = relief_slope(height, position, record.smoothness) * (record.depth * 0.65F);
        const float3 normal = safe_normalize(float3(-slope, 1.0F));
        const Optical_refraction optics{packed_float3(normal), record.depth, record.index, record.dispersion, metal_optical_material_crown};
        const float4 refracted = spectral_refraction(at.clamped_linear(), position, optics);
        const float3 light_dir = safe_normalize(float3(bearing(record.bearing), 0.72F));
        const float3 half_vec = safe_normalize(light_dir + float3(0.0F, 0.0F, 1.0F));
        const float specular = metal::fast::powr(metal::saturate(metal::dot(normal, half_vec)), 18.0F);
        const float slope_mag = metal::saturate(metal::fast::length(slope) * 1.4F);
        const float fresnel = dielectric_fresnel(normal.z, record.index);
        const float shade = (specular * 0.85F + fresnel * 0.35F) * slope_mag;
        const float trough = metal::saturate(-metal::dot(normal.xy, light_dir.xy)) * slope_mag * 0.14F;
        const float4 sculpted = float4(refracted.rgb * (1.0F - trough), refracted.a);
        return at.site.shown(blend_normal_premul(sculpted, at.site.linear(at.site.colors[0]) * shade));
    }
};

struct Fluted_glass {
    shader_fluted_glass record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 position = at.site.position;
        const float pixel = at.site.pixel;
        const float2 across = record.across;
        const float2 along = float2(-across.y, across.x);
        const float phase = metal::fract(metal::dot(position - at.site.bounds.xy, across) / record.pitch + record.phase);
        const float footprint = metal::max(pixel * metal::dot(metal::abs(across), float2(1.0F)) / record.pitch, 1e-4F);
        const float resolved = 1.0F - metal::smoothstep(1.0F / 3.0F, 1.0F / 2.0F, footprint);
        const auto tap = at.clamped_linear();
        const auto refracted = [&] {
            const auto profile = [&](const float point) { return rib_section(point, record.profile, record.shoulder).xy; };
            const auto [slope, height] = (profile(phase + footprint * 0.5F) - profile(phase - footprint * 0.5F)) / footprint;
            const float3 normal = safe_normalize(float3(-across * slope * resolved * (record.depth / record.pitch), 1.0F));
            const auto lettered = [&] {
                const float4 first = tap(position + across * pixel);
                const float4 last = tap(position - across * pixel);
                const float edge = metal::fast::length(unpremultiply(first).rgb - unpremultiply(last).rgb) + metal::abs(first.a - last.a);
                return record.contrast.x < record.contrast.y ? metal::smoothstep(record.contrast.x, record.contrast.y, edge) : metal::step(record.contrast.x, edge);
            };
            const float legibility = record.legibility > 0.0F ? 1.0F - record.legibility * lettered() : 1.0F;
            const Optical_refraction optics{packed_float3(normal), record.depth * legibility, record.index, 0.0F, metal_optical_material_crown};
            const float2 displaced = optical_refraction_position(position, optics, record.index);
            const float2 smear = along * record.diffusion * legibility;
            const float2 cross = across * (record.diffusion * record.cross_blur * legibility);
            const float4 blurred =
                record.diffusion > 0.0F ? (2.0F * tap(displaced) + tap(displaced + smear) + tap(displaced - smear) + 0.5F * (tap(displaced + cross) + tap(displaced - cross))) * 0.2F : tap(displaced);
            const float valley = metal::mix(record.valley, 1.0F, metal::saturate(height));
            const float4 shaded = float4(blurred.rgb * valley, blurred.a);
            const float reflectance = record.rim * metal::fma(record.reflectance.y, dielectric_fresnel(normal.z, record.index), record.reflectance.x);
            return glass_reflected(at.site, shaded, normal, record.lighting, reflectance);
        };
        const half4 base = at.center();
        const auto glass = [&] {
            const float4 original = at.site.linear(base);
            const auto flat = [&] {
                const float2 smear = along * record.diffusion;
                const float ray = record.depth * (1.0F - 1.0F / record.index);
                const float blur = record.diffusion * record.cross_blur;
                const float2 bend = across * metal::fast::length(float2(ray, blur));
                const auto pair = [&](const float2 offset) { return tap(position + offset) + tap(position - offset); };
                const float4 blurred = (4.0F * original + pair(smear) + pair(bend)) * 0.125F;
                const float mean = rib_section(0.0F, record.profile, record.shoulder).z;
                return float4(blurred.rgb * metal::mix(record.valley, 1.0F, mean), blurred.a);
            };
            const float4 result = resolved >= 1.0F ? refracted() : resolved > 0.0F ? metal::mix(flat(), refracted(), resolved) : flat();
            return at.site.shown(metal::mix(original, result, record.opacity));
        };
        return record.opacity > 0.0F ? glass() : base;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("clear_glass", SwiftUI::Layer, Clear_glass);
INSTANTIATE_IMAGE_EFFECT("liquid_lens", SwiftUI::Layer, Liquid_lens);
INSTANTIATE_IMAGE_EFFECT("glass_bevel", SwiftUI::Layer, Glass_bevel);
INSTANTIATE_IMAGE_EFFECT("glass_relief", SwiftUI::Layer, Glass_relief);
INSTANTIATE_IMAGE_EFFECT("fluted_glass", SwiftUI::Layer, Fluted_glass);
