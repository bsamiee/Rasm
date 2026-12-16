#include <metal_stdlib>

#include "graphics/imaging/procedural/relief.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto glass_cell(const Surface_parameters surface, const uint2 position, const metal::texture2d<float, metal::access::write> output) -> float3 {
    const float2 extent = float2(texture_extent(output));
    const float pitch = metal::min(extent.x, extent.y) * surface.scale;
    return float3(pixel_offset(position, extent) / pitch, pitch);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void surface_raindrops(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_raindrops_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    const float side = metal::min(extent.x, extent.y);
    const float pixel = 1.0F / side;
    const float2 at = pixel_offset(position, extent) * pixel;
    const metal::float2x2 spin = rotation(parameters.direction + M_PI_2_F);
    const float length = parameters.trails > 0.0F ? metal::max(1.0F, parameters.length) : 1.0F;
    const auto reach = [&](const float size, const float, const Scatter_lattice) { return size * length; };
    const auto beaded = [&](const float4 held, const Scattered drop, const float2 offset, const Scatter_lattice) {
        const float radius = drop.size * (1.0F - parameters.variation * drop.draw.w);
        const float2 local = spin * offset / metal::max(radius, pixel);
        const float width = metal::clamp(parameters.softness, metal::min(1.0F, pixel / drop.size), 1.0F);
        const float distance = metal::fast::length(local);
        const float bead = 1.0F - metal::smoothstep(1.0F - width, 1.0F, distance);
        const float lag = metal::saturate(-local.y / length);
        const float taper = 1.0F - metal::smoothstep(0.0F, 1.0F, lag);
        const float trail = parameters.trails * taper * metal::smoothstep(0.0F, 1.0F, -local.y) * metal::saturate(1.0F - metal::abs(local.x) * 2.0F / metal::max(taper, pixel));
        const float alpha = metal::saturate(drop.share * drop.gain * metal::min(radius / pixel, 1.0F) * metal::max(bead, trail));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - distance * distance));
        const float2 shift = -(1.0F + parameters.lens) * side * offset * (1.0F + dome) * bead;
        return alpha > held.w ? float4(shift, trail * (1.0F - bead), alpha) : held;
    };
    output.write(scatter_fold(parameters.elements, at, reach, pixel, varied_across(extent), float4(0.0F), beaded), position);
}

[[kernel]] void surface_blocks(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 edge = 2.0F * metal::fract(glass_cell(parameters, position, output).xy) - 1.0F;
    const float2 bevel = 1.0F - edge * edge * (edge * edge);
    output.write(float4(0.0F, 0.0F, bevel.x * bevel.y, 1.0F), position);
}

[[kernel]] void surface_canvas(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 cell = glass_cell(parameters, position, output).xy;
    const auto [across, down] = metal::fast::sinpi(2.0F * (cell - metal::rint(cell)));
    output.write(float4(0.0F, 0.0F, 0.5F + 0.5F * across * down, 1.0F), position);
}

[[kernel]] void surface_frosted(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_frosted_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 cell = glass_cell(parameters.surface, position, output).xy;
    output.write(float4(0.0F, 0.0F, 0.5F + 0.5F * fbm(cell, parameters.octaves, branch(seeded(parameters.surface.seed), 2U)), 1.0F), position);
}

[[kernel]] void surface_tiny_lens(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 centered = metal::fract(glass_cell(parameters, position, output).xy) - 0.5F;
    output.write(float4(0.0F, 0.0F, metal::fast::sqrt(metal::max(0.0F, 1.0F - 4.0F * metal::length_squared(centered))), 1.0F), position);
}
