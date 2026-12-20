#include <metal_stdlib>

#include "graphics/imaging/finish/television.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_normals_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint line = parameters.has_lines != 0U ? scanline(position.y, parameters.lines, output.get_height()) : position.y;
    output.write(normal_draws(int4(int(position.x), int(line), 0, 0), seeded(parameters.seed)), position);
}

[[kernel]] void tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_tiled_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(parameters.tile));
    const float2 offset = parameters.has_seed != 0U ? metal::floor(unit_draws(int4(0), seeded(parameters.seed)).xy * extent) : float2(0.0F);
    const auto frame = transform(parameters.frame);
    const float2 site = frame * float3(shading::sample_position(position), 1.0F);
    constexpr auto wrap = metal_wrap_mode_code_periodic;
    const auto sample = [&](const float2 at) { return bilinear(parameters.tile, at, wrap, wrap, offset); };
    const float2 width = float2(metal::length(frame[0]), metal::length(frame[1]));
    const float2 taps = metal::saturate(width - 1.0F) / (2.0F * metal::sqrt(3.0F));
    const auto filtered = [&] {
        const float2 dx = frame[0] * taps.x;
        const float2 dy = frame[1] * taps.y;
        const auto axis = [&](const float2 p) { return taps.x > 0.0F ? 0.5F * (sample(p - dx) + sample(p + dx)) : sample(p); };
        return taps.y > 0.0F ? 0.5F * (axis(site - dy) + axis(site + dy)) : axis(site);
    };
    output.write(metal::any(taps > 0.0F) ? filtered() : sample(site), position);
}

[[kernel]] void noise(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_noise_parameters& parameters [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto frame = transform(parameters.frame);
    const float4 point(frame * float3(shading::sample_position(position), 1.0F), 0.0F, parameters.fourth_coordinate);
    const float level = noise_sample(parameters.source, point, seeded(parameters.seed), noise_footprint(frame)).value;
    output.write(float4(float3(level), 1.0F), position);
}
