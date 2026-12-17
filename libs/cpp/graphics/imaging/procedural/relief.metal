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
    const auto beaded = [&](const float4 held, const Scattered drop, const float2 offset) __attribute__((always_inline)) {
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
    const auto leveled = [&](const auto& self, const float4 held, const int level) __attribute__((always_inline)) -> float4 {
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
        const float perp_limit = max_size + half_cell * (metal::abs(row0.x) + metal::abs(row0.y));
        const bool x_major = metal::abs(row1.x) >= metal::abs(row1.y);
        const float dm = x_major ? row1.x : row1.y;
        const float dn = x_major ? row1.y : row1.x;
        const float slope = metal::abs(dm) > 1e-6F ? dn / dm : 0.0F;
        const float n_half = metal::abs(dm) > 1e-6F ? perp_limit / (metal::abs(dm) * lattice.cell) + 1e-4F : 0.0F;
        const bool cull_oriented = length > 1.0F && metal::abs(dm) > 1e-6F;
        const float om = x_major ? lattice.origin.x : lattice.origin.y;
        const float on = x_major ? lattice.origin.y : lattice.origin.x;
        const float am = x_major ? at.x : at.y;
        const float an = x_major ? at.y : at.x;
        const int m_first = x_major ? first.x : first.y;
        const int m_last = x_major ? last.x : last.y;
        const int n_first = x_major ? first.y : first.x;
        const int n_last = x_major ? last.y : last.x;
        const auto near_site = [&](const float2 site) __attribute__((always_inline)) {
            const float2 local = spin * (at - site);
            return metal::abs(local.x) <= max_size && local.y <= max_size && local.y >= -length * max_size;
        };
        const auto band = [&](const int m) __attribute__((always_inline)) -> int2 {
            const float cm = om + lattice.cell * (float(m) + 0.5F);
            const float n_mid = (an + (cm - am) * slope - on) / lattice.cell - 0.5F;
            return cull_oriented ? int2(metal::max(n_first, int(metal::ceil(n_mid - n_half))), metal::min(n_last, int(metal::floor(n_mid + n_half)))) : int2(n_first, n_last);
        };
        const auto visit = [&](const float4 sum, const int2 cell) __attribute__((always_inline)) -> float4 {
            const Scattered drop = scatter_element_when(scatter, lattice, cell, pixel, read, near_site);
            return drop.share > 0.0F ? beaded(sum, drop, at - drop.site) : sum;
        };
        const auto walk = [&](const auto& again, const float4 sum, const int m, const int n, const int n_hi) __attribute__((always_inline)) -> float4 {
            const int2 cell = x_major ? int2(m, n) : int2(n, m);
            const float4 next = n <= n_hi ? visit(sum, cell) : sum;
            if (m == m_last && n >= n_hi) {
                return next;
            }
            const bool advance_m = n >= n_hi;
            const int next_m = advance_m ? m + 1 : m;
            const int2 next_band = advance_m ? band(next_m) : int2(n + 1, n_hi);
            [[clang::musttail]] return again(again, next, next_m, next_band.x, next_band.y);
        };
        const auto run = [&]() __attribute__((always_inline)) {
            const int2 start_band = band(m_first);
            return walk(walk, held, m_first, start_band.x, start_band.y);
        };
        const float4 painted = metal::all(first <= last) ? run() : held;
        if (level + 1 == int(scatter.levels)) {
            return painted;
        }
        [[clang::musttail]] return self(self, painted, level + 1);
    };
    const int start = scatter.flying != 0U && metal::fract(scatter.zoom) > 0.0F ? -1 : 0;
    output.write(scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F ? float4(0.0F) : leveled(leveled, float4(0.0F), start), position);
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
