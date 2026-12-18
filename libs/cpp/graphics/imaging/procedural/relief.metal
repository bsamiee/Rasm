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
    const float2 row0(spin[0][0], spin[1][0]);
    const float2 row1(spin[0][1], spin[1][1]);
    const metal_scatter_parameters scatter = parameters.elements;
    const float jitter = 1.0F - scatter.evenness;
    const float2 slopes(scatter.growth, scatter.rise);
    const float2 limits = metal::max(float2(scatter.size.value, scatter.gain.value), 0.0F) * metal::max(float2(scatter.size.least, scatter.gain.least), 1.0F);
    const auto read = varied_across(extent);
    const auto beaded = [&](const float4 held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) {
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
    const auto planned = [&](const int level) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float2 most = limits * metal::fast::exp2(slopes * lattice.depth + metal::max(slopes, 0.0F));
        const float max_size = metal::max(most.x, pixel);
        const float half_cell = 0.5F * jitter * lattice.cell;
        const float2 center = at + (0.5F * (length - 1.0F) * max_size) * row1;
        const float2 half_box = max_size * (metal::abs(row0) + 0.5F * (length + 1.0F) * metal::abs(row1));
        const float2 point = (center - lattice.origin) / lattice.cell - 0.5F;
        const float2 spread = half_box / lattice.cell + 0.5F * jitter;
        const int2 first = int2(metal::ceil(point - spread));
        const int2 last = int2(metal::floor(point + spread));
        const bool x_major = metal::abs(row1.x) >= metal::abs(row1.y);
        const float dm = x_major ? row1.x : row1.y;
        const float dn = x_major ? row1.y : row1.x;
        const bool steered = metal::abs(dm) > 1e-6F;
        const float across = steered ? (max_size + half_cell * (metal::abs(row0.x) + metal::abs(row0.y))) / (metal::abs(dm) * lattice.cell) + 1e-4F : 0.0F;
        const float4 axes = x_major ? float4(lattice.origin, at) : float4(lattice.origin.yx, at.yx);
        const int4 cells = x_major ? int4(first.x, last.x, first.y, last.y) : int4(first.y, last.y, first.x, last.x);
        return Scatter_band{axes, cells, lattice, steered ? dn / dm : 0.0F, across, max_size, x_major, length > 1.0F && steered};
    };
    const auto near = [&](const Scatter_band plan, const float2 site) __attribute__((always_inline)) {
        const float2 local = spin * (at - site);
        return metal::abs(local.x) <= plan.reach && local.y <= plan.reach && local.y >= -length * plan.reach;
    };
    output.write(scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F
                     ? float4(0.0F)
                     : scatter_swept(scatter, at, pixel, read, float4(0.0F), planned, near, beaded, scatter_start(scatter), int(scatter.levels) - 1),
        position);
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
