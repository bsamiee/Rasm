#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint {
    const uint count = uint(metal::max(lines, 1));
    return row * (count / height) + (row * (count % height) + count / 2U) / height;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    constexpr float gauss_tap = 0.28867513F;
    const auto sample = [&](const float2 at) { return bilinear(parameters.tile, at, wrap, wrap, offset); };
    const auto stepped = [](const float2 step) { return step * (gauss_tap * metal::sqrt(metal::saturate(1.0F - safe_div(1.0F, metal::length_squared(step))))); };
    const auto averaged = [](const float2 step, const auto read) { return metal::any(step != 0.0F) ? 0.5F * (read(-step) + read(step)) : read(step); };
    const auto row = [&](const float2 down) { return averaged(stepped(frame[0]), [&](const float2 across) { return sample(site + down + across); }); };
    output.write(averaged(stepped(frame[1]), row), position);
}

[[kernel]] void noise(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_noise_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto frame = transform(parameters.frame);
    const float4 point(frame * float3(shading::sample_position(position), 1.0F), 0.0F, parameters.fourth_coordinate);
    const float level = noise_sample(parameters.source, point, seeded(parameters.seed), metal::float2x2(frame[0], frame[1])).value;
    output.write(float4(float3(level), 1.0F), position);
}
