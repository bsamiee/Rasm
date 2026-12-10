#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Sampled = metal::texture2d<float, metal::access::sample>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float pyramid[5] = {1.0F / 16.0F, 4.0F / 16.0F, 6.0F / 16.0F, 4.0F / 16.0F, 1.0F / 16.0F};
constant float upsample_weights[2][3] = {{1.0F, 6.0F, 1.0F}, {0.0F, 4.0F, 4.0F}};
constant float3 ghost_tints[4] = {float3(0.0F), float3(0.0F, 1.0F, 1.0F), float3(1.0F, 1.0F, 0.0F), float3(1.0F, 0.0F, 1.0F)};
constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto upsampled(const Read coarse, const uint2 position) -> float4 {
    const int2 base = int2(position) >> 1;
    const int2 odd = int2(position) & 1;
    float4 sum = float4(0.0F);
    for (int down = odd.y - 1; down <= 1; ++down) {
        const float wy = upsample_weights[odd.y][down + 1];
        for (int across = odd.x - 1; across <= 1; ++across) {
            const float wx = upsample_weights[odd.x][across + 1];
            sum += (wx * wy) * texel(coarse, base + int2(across, down), rasm_metal_wrap_mode_code_mirror, rasm_metal_wrap_mode_code_mirror);
        }
    }
    return sum / 64.0F;
}

inline auto ghost_copy(const Sampled source, const float2 middle, const float2 offset, const float reach, const float scale) -> float4 {
    const float weight = 1.0F - metal::abs(scale) * reach;
    return weight > 0.0F ? weight * source.sample(linear_zero, middle + scale * offset) : float4(0.0F);
}

inline auto spencer(const float degrees) -> float {
    return 0.384F * 2.61e6F * metal::exp(-metal::pow(degrees / 0.02F, 2.0F)) + 0.478F * 20.91F / metal::pow(degrees + 0.02F, 3.0F) + 0.138F * 72.37F / metal::pow(degrees + 0.02F, 2.0F);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(Write output [[texture(0)]], Read finer [[texture(1)]], constant Bloom_downsample& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    float4 sum = float4(0.0F);
    for (int down = -2; down <= 2; ++down) {
        for (int across = -2; across <= 2; ++across) {
            const float4 color = clamped(finer, 2 * int2(position) + int2(across, down));
            const float4 tap = parameters.weighted != 0 ? (1.0F / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b)))) * float4(color.rgb, 1.0F) : color;
            sum += pyramid[across + 2] * pyramid[down + 2] * tap;
        }
    }
    output.write(parameters.weighted == 0 ? sum : sum.a > 0.0F ? float4(sum.rgb / sum.a, 0.0F) : float4(0.0F), position);
}

[[kernel]] void
bloom_merge(Write output [[texture(0)]], Read fine [[texture(1)]], Read coarse [[texture(2)]], constant Bloom_merge& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(parameters.fine * fine.read(position) + parameters.coarse * upsampled(coarse, position), position);
}

[[kernel]] void ghost_sources(Write output [[texture(0)]], Sampled narrow [[texture(1)]], Sampled wide [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0F;
    const float2 offset = float2(position) + 0.5F - middle;
    const float reach = metal::length(offset / middle);
    output.write(ghost_copy(narrow, middle, offset, reach, 2.13F) + ghost_copy(wide, middle, offset, reach, -0.97F), position);
}

[[kernel]] void ghost_copies(Write output [[texture(0)]], Sampled prior [[texture(1)]], constant Ghost_copies& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    float4 sum = prior.read(position);
    if (parameters.iterations == 0) {
        output.write(sum, position);
        return;
    }
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0F;
    const float2 offset = float2(position) + 0.5F - middle;
    const float reach = metal::length(offset / middle);
    for (uint copy = 0; copy < 4; ++copy) {
        const float remaining = float(parameters.iterations - parameters.pass) - (float(copy) + (parameters.iterations % 2 == 1 ? 0.5F : 0.0F)) / 4.0F;
        const float spread = 2.1F * remaining / float(parameters.iterations);
        const float3 tint = (1.0F - ghost_tints[copy] * parameters.modulation) / 4.0F;
        const float scale = copy % 2 == 1 ? (spread != 0.0F ? -0.99F / spread : 0.0F) : spread;
        const float3 color = scale != 0.0F ? ghost_copy(prior, middle, offset, reach, scale).rgb : float3(0.0F);
        sum.rgb += metal::select(float3(0.0F), tint * color, tint != 0.0F);
    }
    output.write(sum, position);
}

[[kernel]] void spread_veiling(Write output [[texture(0)]], constant Spread_veiling_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 at = int2(position) + int2(parameters.block.left, parameters.block.top);
    const int2 size = int2(parameters.block.width, parameters.block.height);
    output.write(metal::all(at >= 0) && metal::all(at < size) ? float4(spencer(parameters.degrees_per_pixel * metal::length(float2(at) - float2(size - 1) * 0.5F))) : float4(0.0F), position);
}
