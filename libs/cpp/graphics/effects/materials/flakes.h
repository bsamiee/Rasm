#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/grains.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const auto footprint = chart_footprint(at) / float2(record.pitch);
        const float reach = footprint.reach();
        const float2 size = 1.0F + float2(-1.0F, 1.0F) * metal::saturate(record.radius_variation);
        const float2 radii = metal::min(0.5F / size.y, record.flake_radius) * size;
        const float2 limits = record.slope_range;
        const float2 alpha(record.dark.a, record.light.a);
        const auto average = [&] {
            const float area = record.density * M_PI_F * uniform_mean_square(radii);
            const float2 square = limits * limits;
            const float2 stretch = metal::sqrt(1.0F + square);
            const float2 primitive = metal::asinh(limits);
            const float2 small = limits * square * (1.0F / 3.0F + square * (-1.0F / 10.0F + square * (3.0F / 56.0F - square * (5.0F / 144.0F))));
            const float2 second = metal::select(0.5F * (limits * stretch - primitive), small, metal::abs(limits) < 0.25F);
            const float span = limits.y - limits.x;
            const float middle = 0.5F * (limits.x + limits.y);
            const float2 projected = metal::abs(span) > metal::sqrt(FLT_EPSILON) * metal::max(stretch.x, stretch.y) ? float2(primitive.y - primitive.x, second.y - second.x) / span
                                                                                                                    : float2(1.0F, middle * middle) * metal::rsqrt(1.0F + middle * middle);
            const float tint = 0.5F * (record.tint_range.x + record.tint_range.y);
            return metal::float2x4(area * float4(projected.x, projected.x * tint, 0.0F, projected.y * metal::mix(alpha.x, alpha.y, tint)), float4(0.0F));
        };
        const auto flake = [&](const float2 id, const float2 point) {
            const float4 geometry = field.drawn(id, 11U);
            const float radius = metal::mix(radii.x, radii.y, geometry.z);
            const float2 center = 0.5F + (geometry.xy - 0.5F) * metal::min(record.center_jitter, 1.0F - 2.0F * radius);
            const float2 delta = point - center;
            const auto facet = [&] {
                const float4 draw = field.drawn(id, 12U);
                const float tilt = metal::mix(limits.x, limits.y, draw.y);
                const float2 slope = tilt * bearing(math_tau * draw.x);
                const float tint = metal::mix(record.tint_range.x, record.tint_range.y, draw.z);
                const float secant = metal::precise::length(float2(1.0F, tilt));
                const float2 projected = slope / secant;
                const auto lift = [&](const float2 p) { return p + slope * (metal::dot(projected, p) * (secant / (1.0F + secant))); };
                const auto disc = disc_moments(lift(delta), lift(footprint.dx), lift(footprint.dy), radius);
                const float visible = disc.area * metal::mix(alpha.x, alpha.y, tint);
                return metal::float2x4(float4(disc.area, disc.area * tint, metal::dot(disc.first, projected), visible * tilt * tilt), visible * float4(slope, axial_moment(slope)));
            };
            return radius > 0.0F && geometry.w < record.density && metal::length_squared(delta) < (radius + reach) * (radius + reach) ? facet() : metal::float2x4(0.0F);
        };
        const metal::float2x4 empty(0.0F);
        const auto sample = radii.y > 0.0F && record.density > 0.0F ? disc_population(footprint, empty, flake, average) : empty;
        const float4 material = sample[0];
        const float coverage = metal::saturate(material.x);
        const float tint = safe_div(material.y, material.x);
        const float relief = record.pitch * material.z;
        const float4 particle = coverage * metal::mix(premultiply(record.dark), premultiply(record.light), tint);
        const float4 associated = premultiply(record.binder, 1.0F - coverage) + particle;
        const float4 conditional = safe_div(sample[1], float4(particle.a));
        const float2 slope = conditional.xy;
        const float mean_square = metal::length_squared(slope);
        const float second_moment = safe_div(material.w, particle.a);
        const float variance = metal::max(second_moment - mean_square, 0.0F);
        const float2 axial = conditional.zw - axial_moment(slope);
        const float2 orientation = safe_div(axial, float2(metal::max(variance, metal::length(axial))));
        const float exposure = safe_div(particle.a, associated.a);
        const float mixed_variance = 0.5F * exposure * metal::max(second_moment - exposure * mean_square, 0.0F);
        const float roughness = phase_roughness(field.finish.surface.roughness, record.flake_roughness, exposure, mixed_variance);
        return field.built(unpremultiply(associated), record.embed_depth * coverage + relief, roughness)
            .marked(float4(coverage, relief, tint, 0.5F * coverage * variance))
            .oriented(orientation)
            .sloped(float3(slope, 0.0F))
            .alloyed(exposure);
    }
};

#endif
