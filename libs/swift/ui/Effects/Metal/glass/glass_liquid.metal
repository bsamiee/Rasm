#include "glass.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Drop_hit {
    packed_float2 site;
    float size;
    float gain;
    float cover;
};

struct Organic_glass {
    shader_organic_glass record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 half_size = at.site.half_size();
        const float2 local = at.site.centered();
        const auto contour = sdf_shape_contour(local, half_size * record.footprint, record.corner * metal::min(half_size.x, half_size.y), true);
        const float2 radial = local - record.center;
        const float2 merge = sdf_smin_cubic_blend(contour.distance, metal::fast::length(radial) - record.droplet, record.smoothness);
        const float shadow = record.shadow > 0.0F ? sdf_analytic_shadow(merge.x - at.site.pixel, record.shadow) : 0.0F;
        const float fill = sdf_aa_fill(merge.x, at.site.pixel);
        const half4 base = at.center();
        const auto glass = [&] {
            const float4 original = at.site.linear(base);
            const float4 behind = blend_normal_premul(original, at.site.linear(at.site.colors[1]) * (shadow * (1.0F - fill)));
            const auto lit = [&] {
                const float depth = metal::max(record.droplet, at.site.pixel);
                const float rim = metal::saturate(1.0F + merge.x / depth);
                const float2 gradient = metal::mix(contour.slope, safe_normalize(radial), merge.y);
                const float2 dome_slope = local / metal::max(half_size, float2(1.0F)) * 0.42F;
                const float3 normal = safe_normalize(float3(gradient * (rim * rim * 2.2F) + dome_slope, 1.0F));
                const float2 source = at.site.position - normal.xy * record.refraction;
                const float4 sampled = glass_sampler(at)(source);
                const float3 optical = sampled.rgb * metal::mix(float3(1.0F), float3(0.88F, 0.93F, 0.98F), 0.14F + 0.36F * rim * rim);
                const float4 refracted = blend_normal_premul(float4(optical, sampled.a), at.site.linear(at.site.colors[0]));
                const float edge = sdf_aa_stroke(merge.x, 1.5F * at.site.pixel, at.site.pixel);
                const float align = metal::dot(gradient, record.lighting.edge);
                const float3 key = record.lighting.count > 0U ? at.site.items<shader_finish_light>()[0].color.rgb : float3(0.0F);
                const float4 rimmed = blend_normal_premul(
                    blend_normal_premul(refracted, float4(0.0F, 0.0F, 0.0F, edge * (0.12F + 0.24F * metal::saturate(-align)))), float4(key, 1.0F) * (edge * (0.3F + 0.55F * metal::saturate(align))));
                return glass_reflected(at.site, rimmed, normal, record.lighting, 0.2F + 0.8F * dielectric_fresnel(normal.z, 1.42F));
            };
            return at.site.shown(fill > 0.0F ? metal::mix(behind, lit(), fill) : behind);
        };
        return fill > 0.0F || shadow > 0.0F ? glass() : base;
    }
};

struct Liquid_drops {
    shader_liquid_drops record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 local = at.site.centered();
        const auto turn = rotation(record.phase.x + math_tau / float(record.count));
        const auto retain = [&](const uint index, const float2 center) {
            const auto draw = [&] { return unit_draws(pcg(uint3(index, record.seed, 0U))).x; };
            const float density = record.density.value;
            const auto following = [&] {
                const float2 position = at.site.bounds.xy + 0.5F * at.site.bounds.zw + center;
                const Coverage_place site{at.site.bounds, position, at.site.pixel, at.site.encoding, at.site.image};
                return varied(record.density, site, [&] { return at.clamped(position); });
            };
            return density > 0.0F
                   && ((record.density.coverage.kind == shader_coverage_kind_constant && record.density.coverage.shape.x == 1.0F && record.density.coverage.inverted == 0U)
                           ? density >= 1.0F || draw() < density
                           : draw() < following());
        };
        const auto merged = [&](const auto& self, const float3 held, const float2 heading, const uint index) __attribute__((always_inline)) -> float3 {
            const float2 center = heading * record.orbit;
            const float2 delta = local - center;
            const float distance = metal::fast::length(delta) - record.radius;
            const auto beaded = [&] {
                const auto [nearest, share] = sdf_smin_cubic_blend(held.z, distance, record.smoothness);
                return float3(metal::mix(held.xy, safe_normalize(delta), share), nearest);
            };
            const float3 next = distance <= record.smoothness + at.site.pixel && retain(index, center) ? beaded() : held;
            return index + 1U < record.count ? self(self, next, turn * heading, index + 1U) : next;
        };
        const float3 drops = merged(merged, float3(0.0F, 0.0F, FLT_MAX), bearing(record.phase.y), 0U);
        const float fill = sdf_aa_fill(drops.z, at.site.pixel);
        const half4 base = at.center();
        const auto lit = [&] {
            const float rim = metal::saturate(1.0F + drops.z / metal::max(record.radius, at.site.pixel));
            const float3 normal = safe_normalize(float3(drops.xy * (2.0F * rim), 1.0F));
            const float2 source = at.site.position - normal.xy * (record.radius * record.refraction);
            const float4 original = at.site.linear(base);
            const float4 refracted = glass_sampler(at)(source);
            const float edge = sdf_aa_stroke(drops.z, at.site.pixel, at.site.pixel);
            const float4 edged = blend_normal_premul(refracted, at.site.linear(at.site.colors[0]) * edge);
            const float fresnel = dielectric_fresnel(normal.z, 1.333F);
            return at.site.shown(metal::mix(original, glass_reflected(at.site, edged, normal, record.lighting, fresnel), fill));
        };
        return fill > 0.0F && record.radius > 0.0F ? lit() : base;
    }
};

struct Jelly {
    shader_jelly record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 inverse_stretch = 1.0F / (1.0F + record.squash * float2(1.0F, -0.5F));
        const float2 local = at.site.centered();
        const float2 extent = at.site.half_size() * record.footprint;
        const Field_contour edge = sdf_shape_contour(local * inverse_stretch, extent, metal::min(extent.x, extent.y) * 0.38F, true);
        const float outer = edge.distance - record.edge;
        const float shadow = sdf_analytic_shadow(outer + 0.04F * metal::min(extent.x, extent.y), metal::max(record.edge * 1.4F, 6.0F * at.site.pixel));
        const float fill = sdf_aa_fill(outer, at.site.pixel);
        const half4 base = at.center();
        const auto lit = [&] {
            const float span = metal::max(metal::min(extent.x, extent.y) * 0.55F + record.edge, at.site.pixel);
            const float cushion = metal::saturate(-outer / span);
            const float rim = 1.0F - cushion;
            const float dome = metal::fast::sqrt(metal::saturate(1.0F - rim * rim));
            const float2 phase = local * record.frequency + record.phase;
            const float2 sine = metal::sin(phase);
            const float2 cosine = metal::cos(phase);
            const float swell = record.swell * record.thickness;
            const float depth = record.thickness * (0.35F + 0.65F * dome) + swell * sine.x * cosine.y;
            const float2 shoulder = edge.slope * inverse_stretch * (rim * 1.65F / metal::max(dome, 0.22F));
            const float2 ripple = swell * record.frequency * float2(cosine.x * cosine.y, -sine.x * sine.y);
            const float3 normal = safe_normalize(float3(shoulder + ripple, 1.0F));
            const float4 tint = unpremultiply(at.site.linear(at.site.colors[0]));
            const float optical = metal::clamp(record.absorption * depth * 0.045F, 0.0F, 3.5F);
            const float3 attenuation = metal::fast::exp(-metal::max(1.0F - tint.rgb, 0.05F) * (optical * tint.a));
            const auto tap = glass_sampler(at);
            const float2 shift = normal.xy * (depth * 0.72F);
            const float4 center_ref = tap(at.site.position - shift);
            const float3 dispersed(tap(at.site.position - shift * 0.94F).r, center_ref.g, tap(at.site.position - shift * 1.06F).b);
            const float3 transmitted = dispersed * attenuation;
            const float subsurface = metal::saturate(0.18F + 0.42F * rim * rim) * tint.a;
            const float3 body = metal::mix(transmitted, tint.rgb * (0.45F + 0.55F * dome), subsurface * 0.65F);
            const float fresnel = dielectric_fresnel(normal.z, 1.44F);
            const float4 glossy = glass_reflected(at.site, float4(body, metal::max(center_ref.a, tint.a)), normal, record.lighting, 0.18F + 0.82F * fresnel);
            const float3 inner_glow = tint.rgb * (0.28F * rim * rim * (1.0F - 0.5F * rim) * tint.a);
            const float4 original = at.site.linear(base);
            const float4 cast = blend_normal_premul(original, float4(0.0F, 0.0F, 0.0F, shadow * 0.22F * (1.0F - fill)));
            const float4 jelly = float4(glossy.rgb + inner_glow, glossy.a);
            return at.site.shown(fill > 0.0F ? metal::mix(cast, jelly, fill) : cast);
        };
        return fill > 0.0F || shadow > 0.0F ? lit() : base;
    }
};

struct Glass_drops {
    shader_glass_drops record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at.site;
        const float side = metal::min(site.extent().x, site.extent().y);
        const float pixel = site.pixel / side;
        const auto read = scatter_reader(record.drops, site.place(), [&](const float2 point) __attribute__((always_inline)) { return at.clamped(point); });
        const auto reach = [](const float radius, const float, const Scatter_lattice) { return radius; };
        const auto placement = record.drops.elements;
        const float2 point = site.centered() / side;
        const auto nearest = [&](const Drop_hit held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) -> Drop_hit {
            const float cover = scatter_disc(drop, offset, record.softness, pixel) * drop.share;
            return cover > held.cover ? Drop_hit{packed_float2(drop.site), drop.size, drop.gain, cover} : held;
        };
        const half4 base = at.center();
        const auto bent = [&](const Drop_hit selected) __attribute__((always_inline)) -> half4 {
            const float2 radial = (point - float2(selected.site)) / metal::max(selected.size, pixel);
            const float dome = metal::fast::sqrt(metal::saturate(1.0F - metal::length_squared(radial)));
            const float3 normal(radial, dome);
            const float depth = selected.size * side;
            const Optical_refraction optics{packed_float3(normal), depth * record.depth, record.index, 0.0F, metal_optical_material_water};
            const float2 source = optical_refraction_position(site.position, optics, record.index);
            const float4 refracted = glass_sampler(at)(source);
            const float distance = (metal::fast::length(radial) - 1.0F) * depth;
            const float edge = sdf_aa_stroke(distance, record.rim * site.pixel, site.pixel);
            const float4 rim = blend_normal_premul(refracted, site.linear(site.colors[0]) * edge);
            const float fresnel = dielectric_fresnel(dome, record.index);
            return site.shown(metal::mix(site.linear(base), glass_reflected(site, rim, normal, record.lighting, fresnel, selected.gain), selected.cover));
        };
        const auto shown = [&](const Drop_hit selected) __attribute__((always_inline)) { return selected.cover > 0.0F ? bent(selected) : base; };
        return scatter_fold(placement, point, reach, pixel, read, Drop_hit{}, nearest, shown);
    }
};

struct Caustics {
    shader_caustics record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 raw = at.site.centered();
        const float freq = metal::max(metal::fast::length(record.across), 1e-4F);
        const float2 warp_uv = raw * (freq * 0.45F) + float2(record.phase.x * 0.25F, -record.phase.y * 0.25F);
        const auto warped = [&] {
            const float2 noise(gradient_noise(warp_uv, 17U), gradient_noise(warp_uv + float2(7.3F, 11.9F), 31U));
            return raw + noise * (record.turbulence / freq);
        };
        const auto lit = [&] {
            const float2 point = record.turbulence > 0.0F ? warped() : raw;
            const float4 phase = record.across * point.x + record.down * point.y + record.phase;
            const float4 sine = metal::fast::sinpi(phase);
            const float4 cosine = metal::fast::cospi(phase);
            const float4 slopes = record.distance * sine;
            const float2 shift(metal::dot(record.across, slopes), metal::dot(record.down, slopes));
            const float4 scale = (M_PI_F * record.focusing) * record.distance;
            const float4 across_sq = record.across * record.across;
            const float4 down_sq = record.down * record.down;
            const float4 cross_axis = record.across * record.down;
            const auto focus_of = [&](const float4 wave) {
                const float4 curvature = scale * wave;
                const float2 diagonal = float2(1.0F) + float2(metal::dot(across_sq, curvature), metal::dot(down_sq, curvature));
                const float cross = metal::dot(cross_axis, curvature);
                return metal::clamp(1.0F / metal::max(diagonal.x * diagonal.y - cross * cross, 0.22F), 0.65F, 2.35F);
            };
            const float center = focus_of(cosine);
            const auto dispersed = [&] {
                const float shift_cos = metal::fast::cospi(record.dispersion);
                const float shift_sin = metal::fast::sinpi(record.dispersion);
                return float3(focus_of(cosine * shift_cos + sine * shift_sin), center, focus_of(cosine * shift_cos - sine * shift_sin));
            };
            const float3 focus = record.dispersion != 0.0F ? dispersed() : float3(center);
            const float4 refracted = glass_sampler(at)(at.site.position + shift);
            const float3 tint = metal::saturate(at.site.linear(at.site.colors[0]).rgb);
            const float3 bright = metal::max(focus - 1.0F, 0.0F);
            const float3 shaded = refracted.rgb * metal::mix(float3(1.0F), focus, 0.55F) + bright * tint * (0.42F * refracted.a);
            return at.site.shown(float4(shaded, refracted.a));
        };
        return metal::any(record.distance > 0.0F) ? lit() : at.center();
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT("organic_glass", layer_effect, Organic_glass);
INSTANTIATE_KERNEL("image_organic_glass", image_effect, Organic_glass);
INSTANTIATE_EFFECT("liquid_drops", layer_effect, Liquid_drops);
INSTANTIATE_KERNEL("image_liquid_drops", image_effect, Liquid_drops);
INSTANTIATE_EFFECT("glass_drops", layer_effect, Glass_drops);
INSTANTIATE_KERNEL("image_glass_drops", image_effect, Glass_drops);
INSTANTIATE_EFFECT("jelly", layer_effect, Jelly);
INSTANTIATE_KERNEL("image_jelly", image_effect, Jelly);
INSTANTIATE_EFFECT("caustics", layer_effect, Caustics);
INSTANTIATE_KERNEL("image_caustics", image_effect, Caustics);
