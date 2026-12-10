#include "metal/shaders/compute/finish/television.h"
#include "metal/shaders/compute/optics/maps.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glass_cell(const Surface_parameters surface, const uint2 position, const float2 extent) -> float2 {
    return pixel_offset(position, extent) / (metal::min(extent.x, extent.y) * surface.scale);
}

inline auto glass_edge(const float width, const float inside) -> float { return width > 0.0F ? metal::smoothstep(0.0F, width, inside) : inside > 0.0F ? 1.0F : 0.0F; }

inline auto glass_plane(const Surface_parameters surface, const float2 extent, const float4 relief) -> float4 {
    return float4(float2(metal::min(extent.x, extent.y) * surface.scale), 1.0F, 1.0F) * relief;
}

inline auto glass_height(const Surface_parameters surface, const float2 extent, const float height) -> float4 { return glass_plane(surface, extent, float4(0.0F, 0.0F, height, 1.0F)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant rasm_metal_normals_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint line = parameters.has_lines != 0 ? scanline(position.y, parameters.lines, output.get_height()) : position.y;
    output.write(normal_draws(int4(int(position.x), int(line), 0, 0), seeded(parameters.seed)), position);
}

[[kernel]] void
tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant rasm_metal_tiled_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 tile = float2(parameters.tile.get_width(), parameters.tile.get_height());
    const float2 offset = parameters.has_seed != 0 ? metal::floor(uniforms(int4(0), seeded(parameters.seed)).xy * tile) : float2(0.0F);
    output.write(bilinear(parameters.tile, transform(parameters.frame) * float3(float2(position) + 0.5F, 1.0F), rasm_metal_wrap_mode_code_periodic, rasm_metal_wrap_mode_code_periodic, offset),
                 position);
}

[[kernel]] void distance(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                         const device uchar* const buffer [[buffer(0)]],
                         constant rasm_metal_grid_origin& origin [[buffer(1)]],
                         const uint2 within [[thread_position_in_grid]]) {
    const rasm_metal_field_program_parameters program = *reinterpret_cast<const device rasm_metal_field_program_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const Field_sample field = field_sample(step_after<rasm_metal_field_program_parameters>(buffer), program, float2(position));
    output.write(float4(field.distance, field.width, 0.0F, 1.0F), position);
}

[[kernel]] void focus(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                      const device uchar* const buffer [[buffer(0)]],
                      constant rasm_metal_grid_origin& origin [[buffer(1)]],
                      const uint2 within [[thread_position_in_grid]]) {
    const rasm_metal_focus_parameters parameters = *reinterpret_cast<const device rasm_metal_focus_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float reach = metal::clamp(field_sample(step_after<rasm_metal_focus_parameters>(buffer), parameters.program, float2(position) + 0.5F).distance / parameters.feather, 0.0F, 1.0F);
    output.write(float4(float3(parameters.cap * metal::pow(reach, float(parameters.power))), 1.0F), position);
}

[[kernel]] void surface_raindrops(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  constant Surface_raindrops_parameters& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 at = turned(glass_cell(parameters.surface, position, extent), parameters.direction + M_PI_F / 2.0F) - float2(0.0F, parameters.fall * parameters.surface.time);
    const float4 draw = white(2, float4(at, 0.0F, 0.0F), seeded(parameters.surface.seed));
    const float radius = 0.5F * parameters.size * (1.0F - parameters.variation * draw.w);
    if (draw.x >= parameters.density || radius <= 0.0F) {
        output.write(float4(0.0F), position);
        return;
    }
    const float2 off = metal::fract(at) - 0.25F - 0.5F * draw.yz;
    const float lag = off.y <= 0.0F ? parameters.trails * (1.0F + off.y / (0.25F + 0.5F * draw.z)) : 0.0F;
    const float drop = glass_edge(radius * parameters.softness, radius - metal::length(off));
    const float trail = glass_edge(0.5F * radius * parameters.softness, 0.5F * radius - metal::abs(off.x));
    const float bead = off.x / (0.5F * radius);
    const float4 relief = float4(drop > 0.0F ? -(1.0F + parameters.lens) * turned(off, -parameters.direction - M_PI_F / 2.0F) : float2(0.0F),
                                 lag * (1.0F - drop) * metal::sqrt(metal::max(0.0F, 1.0F - bead * bead)),
                                 metal::max(drop, lag * trail));
    output.write(glass_plane(parameters.surface, extent, relief), position);
}

[[kernel]] void
surface_blocks(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 edge = metal::abs(2.0F * metal::fract(glass_cell(parameters, position, extent)) - 1.0F);
    const float2 bevel = 1.0F - edge * edge * edge * edge;
    output.write(glass_height(parameters, extent, bevel.x * bevel.y), position);
}

[[kernel]] void
surface_canvas(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 cell = glass_cell(parameters, position, extent);
    output.write(glass_height(parameters, extent, 0.5F + 0.5F * metal::sinpi(2.0F * cell.x) * metal::sinpi(2.0F * cell.y)), position);
}

[[kernel]] void
surface_frosted(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_frosted_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 cell = glass_cell(parameters.surface, position, extent);
    output.write(glass_height(parameters.surface, extent, 0.5F + 0.5F * fbm(2, float4(cell, 0.0F, 0.0F), parameters.octaves, branch(seeded(parameters.surface.seed), 2U))), position);
}

[[kernel]] void
surface_tiny_lens(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 centered = metal::fract(glass_cell(parameters, position, extent)) - 0.5F;
    output.write(glass_height(parameters, extent, metal::sqrt(metal::max(0.0F, 1.0F - 4.0F * metal::length_squared(centered)))), position);
}

[[kernel]] void
noise(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant rasm_metal_noise_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.frame) * float3(float2(position) + 0.5F, 1.0F);
    output.write(float4(float3(noise_sample(parameters.source, float4(point, 0.0F, 0.0F), seeded(parameters.seed)).value), 1.0F), position);
}
