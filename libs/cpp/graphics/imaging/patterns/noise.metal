#include <metal_stdlib>

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_normals_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint rows = output.get_height();
    const uint lines = parameters.has_lines != 0U ? uint(metal::max(parameters.lines, 1)) : rows;
    const uint line = position.y * (lines / rows) + (position.y * (lines % rows) + lines / 2U) / rows;
    output.write(normal_draws(int4(int(position.x), int(line), 0, 0), seeded(parameters.seed)), position);
}

[[kernel]] void tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_tiled_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(parameters.tile));
    const float2 offset = parameters.has_seed != 0U ? metal::floor(unit_draws(int4(0), seeded(parameters.seed)).xy * extent) : float2(0.0F);
    const auto frame = transform(parameters.frame);
    const float2 site = frame * float3(shading::sample_position(position), 1.0F);
    const auto averaged = [](const float2 across, const auto read) {
        constexpr float gauss_tap = 0.28867513F;
        const float2 step = across * (gauss_tap * metal::sqrt(metal::saturate(1.0F - safe_div(1.0F, metal::length_squared(across)))));
        return metal::any(step != 0.0F) ? 0.5F * (read(-step) + read(step)) : read(step);
    };
    const auto sample = [&](const float2 at) { return bilinear(parameters.tile, at, metal_wrap_mode_code_periodic, metal_wrap_mode_code_periodic, offset); };
    output.write(averaged(frame[1], [&](const float2 down) { return averaged(frame[0], [&](const float2 along) { return sample(site + down + along); }); }), position);
}

[[kernel]] void noise(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_noise_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto frame = transform(parameters.frame);
    const float4 point(frame * float3(shading::sample_position(position), 1.0F), 0.0F, parameters.fourth_coordinate);
    const float level = noise_sample<float>(parameters.source, point, seeded(parameters.seed), metal::float2x2(frame[0], frame[1]));
    output.write(float4(float3(level), 1.0F), position);
}
