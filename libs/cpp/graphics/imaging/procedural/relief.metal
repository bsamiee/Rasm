#include <metal_stdlib>

#include "graphics/imaging/optics/maps.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto glass_cell(const Surface_parameters surface, const uint2 position, const float2 extent) -> float2 {
    return pixel_offset(position, extent) * (1.0F / (metal::min(extent.x, extent.y) * surface.scale));
}

inline auto glass_plane(const Surface_parameters surface, const float2 extent, const float4 relief) -> float4 {
    return float4(float2(metal::min(extent.x, extent.y) * surface.scale), 1.0F, 1.0F) * relief;
}

inline auto glass_height(const Surface_parameters surface, const float2 extent, const float height) -> float4 { return glass_plane(surface, extent, float4(0.0F, 0.0F, height, 1.0F)); }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void surface_raindrops(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_raindrops_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const metal::float2x2 spin = rotation(parameters.direction + M_PI_2_F);
    const float2 at = spin * glass_cell(parameters.surface, position, extent) - float2(0.0F, parameters.fall * parameters.surface.time);
    const float4 draw = white(2, float4(at, 0.0F, 0.0F), seeded(parameters.surface.seed));
    const float radius = 0.5F * parameters.size * (1.0F - parameters.variation * draw.w);
    const auto beaded = [&]() -> float4 {
        const float2 off = metal::fract(at) - 0.25F - 0.5F * draw.yz;
        const float2 reach = float2(1.0F, 0.5F) * radius;
        const float2 width = reach * parameters.softness;
        const float2 inside = reach - float2(metal::fast::length(off), metal::abs(off.x));
        const auto [drop, trail] = metal::select(float2(inside > 0.0F), metal::smoothstep(float2(0.0F), width, inside), width > 0.0F);
        const float lag = off.y <= 0.0F ? parameters.trails * (1.0F + off.y / (0.25F + 0.5F * draw.z)) : 0.0F;
        const float bead = off.x / reach.y;
        const float4 relief = float4(metal::select(float2(0.0F), -(1.0F + parameters.lens) * (off * spin), drop > 0.0F),
            lag * (1.0F - drop) * metal::fast::sqrt(metal::max(0.0F, 1.0F - bead * bead)),
            metal::max(drop, lag * trail));
        return glass_plane(parameters.surface, extent, relief);
    };
    output.write(draw.x >= parameters.density || radius <= 0.0F ? float4(0.0F) : beaded(), position);
}

[[kernel]] void surface_blocks(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 edge = 2.0F * metal::fract(glass_cell(parameters, position, extent)) - 1.0F;
    const float2 bevel = 1.0F - edge * edge * (edge * edge);
    output.write(glass_height(parameters, extent, bevel.x * bevel.y), position);
}

[[kernel]] void surface_canvas(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 cell = glass_cell(parameters, position, extent);
    const auto [across, down] = metal::fast::sinpi(2.0F * (cell - metal::rint(cell)));
    output.write(glass_height(parameters, extent, 0.5F + 0.5F * across * down), position);
}

[[kernel]] void surface_frosted(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_frosted_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 cell = glass_cell(parameters.surface, position, extent);
    output.write(glass_height(parameters.surface, extent, 0.5F + 0.5F * fbm(2, float4(cell, 0.0F, 0.0F), parameters.octaves, branch(seeded(parameters.surface.seed), 2U))), position);
}

[[kernel]] void surface_tiny_lens(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 centered = metal::fract(glass_cell(parameters, position, extent)) - 0.5F;
    output.write(glass_height(parameters, extent, metal::fast::sqrt(metal::max(0.0F, 1.0F - 4.0F * metal::length_squared(centered)))), position);
}
