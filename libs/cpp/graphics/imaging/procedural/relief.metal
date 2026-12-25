#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/procedural/relief.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glass_pixel(const Surface_parameters surface, const uint2 position, const float2 extent) -> float3 {
    const float span = (1.0F / metal::min(extent.x, extent.y)) / surface.scale;
    return float3(pixel_offset(position, extent) * span, span);
}

}

inline auto block_height(const float3 cell) -> float {
    const auto local = [](const float2 point) { return 2.0F * metal::fract(point) - 1.0F; };
    const auto quartic = [](const float2 x) { return (x * x) * (x * x); };
    const auto primitive = [&](const float2 point) {
        const float2 x = local(point);
        return 0.1F * x * (1.0F - quartic(x));
    };
    const float2 phase = cell.xy - metal::rint(cell.xy);
    const float tip = metal::fract(0.5F * cell.z);
    const float2 bevel = cell.z >= metal::sqrt(FLT_EPSILON) ? 0.8F + (primitive(phase + tip) - primitive(phase - tip)) / cell.z : 1.0F - quartic(local(phase));
    return bevel.x * bevel.y;
}

inline auto canvas_height(const float3 cell) -> float {
    const auto [across, down] = metal::fast::sinpi(2.0F * (cell.xy - metal::rint(cell.xy)));
    const float visible = safe_div(metal::sinpi(cell.z), M_PI_F * cell.z, 1.0F);
    return 0.5F + 0.5F * across * down * visible * visible;
}

inline auto lens_height(const float3 cell) -> float {
    const auto lens = [&](const float2 offset) {
        const float2 centered = 2.0F * metal::fract(cell.xy + offset) - 1.0F;
        return metal::fast::sqrt(metal::max(0.0F, 1.0F - metal::length_squared(centered)));
    };
    const auto filtered = [&] {
        constexpr float2 nodes(-0.7745966692F, 0.7745966692F);
        const float2 taps = nodes * (0.5F * cell.z);
        const auto row = [&](const float y) { return (5.0F * (lens(float2(taps.x, y)) + lens(float2(taps.y, y))) + 8.0F * lens(float2(0.0F, y))) / 18.0F; };
        return (5.0F * (row(taps.x) + row(taps.y)) + 8.0F * row(0.0F)) / 18.0F;
    };
    constexpr float mean = M_PI_F / 6.0F;
    return cell.z >= 1.0F ? mean : metal::mix(filtered(), mean, metal::smoothstep(0.5F, 1.0F, cell.z));
}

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

template <auto& Height>
[[kernel]] void surface_height(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters, position, float2(texture_extent(output)));
    output.write(float4(0.0F, 0.0F, Height(cell), 1.0F), position);
}

INSTANTIATE_KERNEL("surface_blocks", surface_height, block_height);
INSTANTIATE_KERNEL("surface_canvas", surface_height, canvas_height);
INSTANTIATE_KERNEL("surface_tiny_lens", surface_height, lens_height);

[[kernel]] void surface_frosted(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_frosted_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters.surface, position, float2(texture_extent(output)));
    const float level = fbm(cell.xy, parameters.octaves, branch(seeded(parameters.surface.seed), 2U), cell.z);
    output.write(float4(0.0F, 0.0F, 0.5F + 0.5F * level, 1.0F), position);
}
