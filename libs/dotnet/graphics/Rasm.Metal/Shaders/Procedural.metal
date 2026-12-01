#include <Fields.h>
#include <Hash.h>
#include <Maps.h>
#include <Noise.h>
#include <Sampling.h>
#include <ShaderTypes.h>
#include <Television.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glass_cell(const SurfaceTerms surface, const uint2 position, const float2 extent) -> float2 {
    return (float2(position) + 0.5f - 0.5f * extent) / (metal::min(extent.x, extent.y) * surface.Scale);
}

inline auto glass_edge(const float width, const float inside) -> float { return width > 0.0f ? metal::smoothstep(0.0f, width, inside) : inside > 0.0f ? 1.0f : 0.0f; }

inline auto glass_plane(const SurfaceTerms surface, const float2 extent, const float4 relief) -> float4 { return float4(float2(metal::min(extent.x, extent.y) * surface.Scale), 1.0f, 1.0f) * relief; }

inline auto glass_height(const SurfaceTerms surface, const float2 extent, const float height) -> float4 { return glass_plane(surface, extent, float4(0.0f, 0.0f, height, 1.0f)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device NormalsTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint line = terms.HasLines != 0 ? scanline(position.y, terms.Lines, output.get_height()) : position.y;
    output.write(normal_draws(int4(int(position.x), int(line), 0, 0), seeded(terms.Seed)), position);
}

[[kernel]] void tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device TiledTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 tile = float2(terms.Tile.get_width(), terms.Tile.get_height());
    const float2 offset = terms.HasSeed != 0 ? metal::floor(uniforms(int4(0), seeded(terms.Seed)).xy * tile) : float2(0.0f);
    output.write(bilinear(terms.Tile, transform(terms.Frame) * float3(float2(position) + 0.5f, 1.0f) + offset, WrapModeCodePeriodic, WrapModeCodePeriodic), position);
}

[[kernel]] void distance(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                         const device FieldProgramTerms& program [[buffer(0)]],
                         constant GridOrigin& origin [[buffer(1)]],
                         const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const FieldSample field = field_sample(records_after(program), program, float2(position));
    output.write(float4(field.Distance, field.Width, 0.0f, 1.0f), position);
}

[[kernel]] void focus(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                      const device FocusTerms& terms [[buffer(0)]],
                      constant GridOrigin& origin [[buffer(1)]],
                      const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float reach = metal::clamp(field_sample(records_after(terms), terms.Program, float2(position) + 0.5f).Distance / terms.Feather, 0.0f, 1.0f);
    output.write(float4(float3(terms.Cap * metal::pow(reach, float(terms.Power))), 1.0f), position);
}

[[kernel]] void
surface_raindrops(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device SurfaceRaindropsTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 at = turned(glass_cell(terms.Surface, position, extent), terms.Direction + M_PI_F / 2.0f) - float2(0.0f, terms.Fall * terms.Surface.Time);
    const float4 draw = white(2, float4(at, 0.0f, 0.0f), seeded(terms.Surface.Seed));
    const float2 off = metal::fract(at) - 0.25f - 0.5f * draw.yz;
    const float radius = 0.5f * terms.Size * (1.0f - terms.Variation * draw.w);
    const float lag = off.y <= 0.0f ? terms.Trails * (1.0f + off.y / (0.25f + 0.5f * draw.z)) : 0.0f;
    const float drop = glass_edge(radius * terms.Softness, radius - metal::length(off));
    const float trail = glass_edge(0.5f * radius * terms.Softness, 0.5f * radius - metal::abs(off.x));
    const float bead = off.x / (0.5f * radius);
    const float4 relief = float4(drop > 0.0f ? -(1.0f + terms.Lens) * turned(off, -terms.Direction - M_PI_F / 2.0f) : float2(0.0f),
                                 lag * (1.0f - drop) * metal::sqrt(metal::max(0.0f, 1.0f - bead * bead)),
                                 metal::max(drop, lag * trail));
    output.write(glass_plane(terms.Surface, extent, draw.x < terms.Density ? relief : float4(0.0f)), position);
}

[[kernel]] void surface_blocks(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device SurfaceTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 edge = metal::abs(2.0f * metal::fract(glass_cell(terms, position, extent)) - 1.0f);
    const float2 bevel = 1.0f - edge * edge * edge * edge;
    output.write(glass_height(terms, extent, bevel.x * bevel.y), position);
}

[[kernel]] void surface_canvas(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device SurfaceTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 cell = glass_cell(terms, position, extent);
    output.write(glass_height(terms, extent, 0.5f + 0.5f * metal::sinpi(2.0f * cell.x) * metal::sinpi(2.0f * cell.y)), position);
}

[[kernel]] void
surface_frosted(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device SurfaceFrostedTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 cell = glass_cell(terms.Surface, position, extent);
    output.write(glass_height(terms.Surface, extent, 0.5f + 0.5f * fbm(2, float4(cell, 0.0f, 0.0f), terms.Octaves, branch(seeded(terms.Surface.Seed), 2u))), position);
}

[[kernel]] void
surface_tiny_lens(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device SurfaceTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 centered = metal::fract(glass_cell(terms, position, extent)) - 0.5f;
    output.write(glass_height(terms, extent, metal::sqrt(metal::max(0.0f, 1.0f - 4.0f * metal::length_squared(centered)))), position);
}

[[kernel]] void noise(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device NoiseTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(terms.Frame) * float3(float2(position) + 0.5f, 1.0f);
    output.write(float4(float3(noise_sample(terms.Source, float4(point, 0.0f, 0.0f), seeded(terms.Seed)).Value), 1.0f), position);
}
