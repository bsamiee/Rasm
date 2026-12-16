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
    const float3 cell = glass_cell(parameters.surface, position, output);
    const metal::float2x2 spin = rotation(parameters.direction + M_PI_2_F);
    const float2 at = spin * cell.xy - float2(0.0F, parameters.fall * parameters.surface.time);
    const float4 draw = white(at, seeded(parameters.surface.seed));
    const float radius = 0.5F * parameters.size * (1.0F - parameters.variation * draw.w);
    const auto beaded = [&]() -> float4 {
        const float2 off = metal::fract(at) - 0.25F - 0.5F * draw.yz;
        const float2 reach = float2(1.0F, 0.5F) * radius;
        const float2 width = reach * parameters.softness;
        const float2 inside = reach - float2(metal::fast::length(off), metal::abs(off.x));
        const auto [drop, trail] = parameters.softness > 0.0F ? metal::smoothstep(float2(0.0F), width, inside) : float2(inside > 0.0F);
        const float lag = off.y <= 0.0F ? parameters.trails * (1.0F + off.y / (0.25F + 0.5F * draw.z)) : 0.0F;
        const float bead = off.x / reach.y;
        return float4(metal::select(float2(0.0F), -(1.0F + parameters.lens) * cell.z * (off * spin), drop > 0.0F),
            lag * (1.0F - drop) * metal::fast::sqrt(metal::max(0.0F, 1.0F - bead * bead)),
            metal::max(drop, lag * trail));
    };
    output.write(draw.x >= parameters.density || radius <= 0.0F ? float4(0.0F) : beaded(), position);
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
