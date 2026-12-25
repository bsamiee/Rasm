#include "graphics/imaging/filters/structure_tensor.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void structure_tensor(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    const uint2 position = grid_position();
    const auto taps = clamped_window(source, int2(position), float4(0.0F));
    const auto scharr = [&](const uint along, const uint aside) {
        const auto rise = [&](const uint row) { return taps[4U + along + row * aside - aside] - taps[4U - along + row * aside - aside]; };
        return (3.0F * (rise(0U) + rise(2U)) + 10.0F * rise(1U)).rgb / 32.0F;
    };
    output.write(float4(structure_tensor(scharr(1U, 3U), scharr(3U, 1U)), 1.0F), position);
}

[[kernel]] void structure_blur(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> tensor [[texture(1)]], constant float2& deviation [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr uint pairs = 16U;
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float sigma = metal::max(deviation.x, deviation.y);
    const float2 axis = deviation / metal::max(sigma, FLT_MIN);
    const float4 sum = fold(Steps<pairs>(metal::ceil(1.5F * sigma)), float4(tensor.sample(linear, at).xyz, 1.0F), [&](const uint step, const float4 held) {
        const float near = float(2U * step + 1U);
        const float2 weights = gaussian_weight(float2(near * near, (near + 1.0F) * (near + 1.0F)), sigma);
        const float weight = weights.x + weights.y;
        const float2 reach = axis * (near + weights.y / metal::max(weight, FLT_MIN));
        return held + weight * float4(tensor.sample(linear, at + reach).xyz + tensor.sample(linear, at - reach).xyz, 2.0F);
    });
    output.write(float4(sum.xyz / sum.w, 1.0F), position);
}
