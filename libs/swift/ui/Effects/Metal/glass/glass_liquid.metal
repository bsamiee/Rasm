#include "glass.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Organic_glass {
    shader_organic_glass record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 half_size = at.site.half_size();
        const float2 local = at.site.centered();
        const auto contour = sdf_shape_contour(local, half_size * record.footprint, record.corner * metal::min(half_size.x, half_size.y), true);
        const float2 radial = local - record.center;
        const float2 merge = sdf_smin_cubic_blend(contour.distance, metal::length(radial) - record.droplet, record.smoothness);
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
                const float3 normal = safe_normalize(float3(gradient * (rim * rim * 2.0F), 1.0F));
                const float2 source = at.site.position - normal.xy * record.refraction;
                const float4 refracted = blend_normal_premul(glass_sampler(at)(source), at.site.linear(at.site.colors[0]));
                return glass_reflected(refracted, normal, record.reflection, at.site.linear(at.site.colors[2]).rgb, dielectric_fresnel(normal.z, 1.333F));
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
            const float distance = metal::length(delta) - record.radius;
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
            return at.site.shown(metal::mix(original, glass_reflected(edged, normal, record.reflection, at.site.linear(at.site.colors[1]).rgb, fresnel), fill));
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
        const Field_contour edge = sdf_shape_contour(local * inverse_stretch, extent, metal::min(extent.x, extent.y) * 0.35F, false);
        const float rounding = metal::max(edge.distance, 0.0F);
        const half4 base = at.center();
        const auto lit = [&] {
            const float2 phase = local * record.frequency + record.phase;
            const float2 sine = metal::sin(phase);
            const float2 cosine = metal::cos(phase);
            const float swell = record.swell * record.thickness;
            const float rise = metal::sqrt(metal::max(0.0F, record.edge * record.edge - rounding * rounding));
            const float depth = record.thickness - swell * sine.x * cosine.y + rise;
            const float2 slope = rise * swell * record.frequency * float2(cosine.x * cosine.y, -sine.x * sine.y);
            const float3 normal = safe_normalize(float3(rounding * edge.slope * inverse_stretch + slope, rise));
            const float4 tint = unpremultiply(at.site.linear(at.site.colors[0]));
            const float3 attenuation = metal::exp(-metal::max(1.0F - tint.rgb, 0.0F) * (record.absorption * depth * tint.a));
            const float2 point = at.site.position + normal.xy * (depth * 0.5F);
            const float4 refracted = glass_sampler(at)(point);
            const float alpha = metal::max(refracted.a, tint.a);
            const float4 color = float4(refracted.rgb * attenuation, alpha);
            const float4 reflected = glass_reflected(color, normal, record.reflection, at.site.linear(at.site.colors[1]).rgb, dielectric_fresnel(normal.z, 1.4F));
            const float fill = sdf_aa_fill(rounding - record.edge, at.site.pixel);
            return at.site.shown(metal::mix(at.site.linear(base), reflected, fill));
        };
        return rounding < record.edge + 0.5F * at.site.pixel ? lit() : base;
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
        const auto nearest = [&](const float4 held, const Scattered drop, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
            const float cover = scatter_disc(drop, offset, record.softness, pixel) * drop.share;
            const float2 cell = metal::floor((drop.site - lattice.origin) / lattice.cell);
            return metal::select(held, float4(cell, float(lattice.layer), cover), cover > held.w);
        };
        const float4 selected = scatter_fold(placement, point, reach, pixel, read, float4(0.0F), nearest);
        const half4 base = at.center();
        const auto bent = [&] {
            const auto lattice = scatter_lattice(placement, int(selected.z));
            const Scattered drop = scatter_element(placement, lattice, int2(selected.xy), pixel, read);
            const float2 radial = (point - drop.site) / metal::max(drop.size, pixel);
            const float dome = metal::fast::sqrt(metal::saturate(1.0F - metal::length_squared(radial)));
            const float3 normal(radial, dome);
            const float depth = drop.size * side;
            const Optical_refraction optics{packed_float3(normal), depth * record.depth, record.index, 0.0F, metal_optical_material_water};
            const float2 source = optical_refraction_position(site.position, optics, record.index);
            const float4 refracted = glass_sampler(at)(source);
            const float distance = (metal::length(radial) - 1.0F) * depth;
            const float edge = sdf_aa_stroke(distance, record.rim * site.pixel, site.pixel);
            const float4 rim = blend_normal_premul(refracted, site.linear(site.colors[0]) * edge);
            const float fresnel = dielectric_fresnel(dome, record.index);
            const float3 light = site.linear(site.colors[1]).rgb * drop.gain;
            return site.shown(metal::mix(site.linear(base), glass_reflected(rim, normal, record.reflection, light, fresnel), selected.w));
        };
        return selected.w > 0.0F ? bent() : base;
    }
};

struct Caustics {
    shader_caustics record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 point = at.site.centered();
        const float4 phase = record.across * point.x + record.down * point.y + record.phase;
        const float4 slopes = record.distance * metal::fast::sinpi(phase);
        const float2 shift(metal::dot(record.across, slopes), metal::dot(record.down, slopes));
        const float4 curvature = (M_PI_F * record.focusing) * record.distance * metal::fast::cospi(phase);
        const float2 diagonal = float2(1.0F) + float2(metal::dot(record.across * record.across, curvature), metal::dot(record.down * record.down, curvature));
        const float cross = metal::dot(record.across * record.down, curvature);
        const float area = diagonal.x * diagonal.y - cross * cross;
        const auto lit = [&] {
            const float4 refracted = glass_sampler(at)(at.site.position + shift);
            const float3 tilt = 1.0F + (area - 1.0F) * metal::saturate(at.site.linear(at.site.colors[0]).rgb);
            return at.site.shown(float4(refracted.rgb * tilt, refracted.a));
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
