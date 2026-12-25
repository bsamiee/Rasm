#include <metal_stdlib>

#include "graphics/imaging/procedural/relief.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void surface_raindrops(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_raindrops_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float side = metal::min(extent.x, extent.y);
    const float pixel = 1.0F / side;
    const float2 at = pixel_offset(position, extent) * pixel;
    const metal::float2x2 spin = rotation(parameters.direction + M_PI_2_F);
    const float length = parameters.trails > 0.0F ? metal::max(1.0F, parameters.length) : 1.0F;
    const auto axes = metal::transpose(spin);
    const Scatter_population scatter(parameters.elements);
    const float edge = M_SQRT1_2_F * pixel;
    const auto beaded = [&](const float4 held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) {
        const float radius = metal::max(0.0F, drop.size * (1.0F - parameters.variation * drop.draw.w));
        const float filtered_radius = metal::max(radius, pixel);
        const float2 local = spin * offset / filtered_radius;
        const float footprint = pixel / filtered_radius;
        const float width = metal::clamp(parameters.softness, footprint, 1.0F);
        const float distance = metal::fast::length(local);
        const float lag = metal::saturate(-local.y / length);
        const float taper = 1.0F - metal::smoothstep(0.0F, 1.0F, lag);
        const float trail = parameters.trails * taper * metal::smoothstep(0.0F, 1.0F, -local.y) * metal::saturate(1.0F - metal::abs(local.x) * 2.0F / metal::max(taper, footprint));
        const float ratio = radius / pixel;
        const float resolved = 1.0F - metal::smoothstep(1.0F - width, 1.0F, distance);
        const auto integrated = [&] {
            const float2 center = offset / pixel;
            const float coverage = iris_disc_mass(ratio, float4(center - 0.5F, center + 0.5F));
            return metal::mix(coverage, resolved, metal::smoothstep(0.5F, 1.0F, ratio));
        };
        const float bead = ratio < 1.0F ? integrated() : resolved;
        const float track = trail * metal::min(1.0F, ratio * ratio);
        const float alpha = metal::saturate(drop.share * drop.gain * metal::max(bead, track));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - distance * distance));
        const float2 shift = -(1.0F + parameters.lens) * side * offset * (1.0F + dome) * bead;
        return alpha > held.w ? float4(shift, track * (1.0F - bead), alpha) : held;
    };
    const auto planned = [&](const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float radius = metal::max(scatter_attribute_bound(scatter, lattice).x, pixel);
        const float2 center = (0.5F * (length - 1.0F) * radius) * axes[1];
        const float2 half_box = radius * (metal::abs(axes[0]) + 0.5F * (length + 1.0F) * metal::abs(axes[1])) + edge;
        return scatter_window(lattice, at, float4(center - half_box, center + half_box), scatter.jitter, length > 1.0F ? axes[1] : float2(0.0F), radius + edge, radius);
    };
    const auto near = [&](const Scatter_band plan, const float2 site) __attribute__((always_inline)) {
        const float2 local = spin * (at - site);
        return metal::abs(local.x) <= plan.reach + edge && local.y <= plan.reach + edge && local.y >= -length * plan.reach - edge;
    };
    output.write(scatter_swept(scatter, at, 0.0F, varied_across(extent), float4(0.0F), planned, beaded, near), position);
}

[[kernel]] void glass_texture(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Glass_texture& glass [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float span = 1.0F / (metal::min(extent.x, extent.y) * glass.cell);
    const float2 place = pixel_offset(position, extent) * span;
    const auto pressed = [&](const float2 at) {
        const float2 fallen = metal::powr(metal::abs(2.0F * metal::fract(at) - 1.0F), glass.edge);
        const float height = metal::powr(metal::saturate(1.0F - fallen.x - fallen.y + glass.corners * fallen.x * fallen.y), glass.dome);
        const float side = metal::cospi(metal::floor(at.x) + metal::floor(at.y));
        return metal::mix(height, 0.5F + 0.5F * side * height, glass.woven);
    };
    const auto averaged = [&] {
        constexpr float3 nodes(-0.7745966692F, 0.0F, 0.7745966692F);
        constexpr float3 weights(5.0F / 18.0F, 8.0F / 18.0F, 5.0F / 18.0F);
        const float3 taps = 0.5F * span * nodes;
        const auto row = [&](const float down) {
            return metal::dot(weights, float3(pressed(place + float2(taps.x, down)), pressed(place + float2(taps.y, down)), pressed(place + float2(taps.z, down))));
        };
        const float seen = metal::dot(weights, float3(row(taps.x), row(taps.y), row(taps.z)));
        return metal::mix(seen, glass.mean, metal::smoothstep(0.5F, 1.0F, span));
    };
    const float cells = glass.pressed > 0.0F ? (span < 1.0F ? averaged() : glass.mean) : 0.0F;
    const float rough = glass.roughness > 0.0F ? glass.roughness * fbm(place, glass.octaves, branch(seeded(glass.seed), 2U), span) : 0.0F;
    output.write(float4(0.0F, 0.0F, metal::mix(0.5F, cells, glass.pressed) + 0.5F * rough, 1.0F), position);
}
