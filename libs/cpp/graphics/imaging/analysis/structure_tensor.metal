#include <metal_stdlib>

#include "graphics/shading/filter.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "structure_tensor.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint stated_source [[function_constant(structure_constant_source)]];
constant uint structure_source = metal::is_function_constant_defined(stated_source) ? stated_source : uint(structure_source_picture);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_structure_tensor(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> held [[texture(2)]]) {
    const uint2 position = grid_position();
    const auto changed = [&] {
        const auto taps = clamped_window(source, int2(position), float4(0.0F));
        const auto scharr = [&](const uint along, const uint aside) {
            const auto rise = [&](const uint row) { return taps[4U + along + row * aside - aside] - taps[4U - along + row * aside - aside]; };
            return (3.0F * (rise(0U) + rise(2U)) + 10.0F * rise(1U)).rgb / 32.0F;
        };
        return structure_tensor(scharr(1U, 3U), scharr(3U, 1U));
    };
    const auto bent = [&] {
        const auto normal = [&](const int2 step) {
            const uint2 at = uint2(metal::clamp(int2(position) + step, int2(0), int2(texture_extent(source)) - 1));
            const float4 place = source.read(at);
            const auto delta = [&](const int2 axis) { return shading::surface_delta(source, at, place.xyz, axis); };
            return place.w > 0.0F ? safe_normalize(metal::cross(delta(int2(1, 0)), delta(int2(0, 1)))) : float3(0.0F);
        };
        const float3 own = normal(int2(0));
        const auto turned = [&](const int2 axis) {
            const float3 after = normal(axis);
            const float3 before = normal(-axis);
            const bool3 found(metal::any(own != 0.0F), metal::any(after != 0.0F), metal::any(before != 0.0F));
            return metal::all(found) ? 0.5F * (after - before) : float3(0.0F);
        };
        return structure_tensor(turned(int2(1, 0)), turned(int2(0, 1)));
    };
    const auto measured = [&] {
        switch (Structure_source(structure_source)) {
        case structure_source_picture:
            return changed();
        case structure_source_positions:
            return bent();
        case structure_source_vectors:
            return structure_along(source.read(position).xy);
        }
    };
    output.write(float4(measured() + read_or(held, position, float4(0.0F)).xyz, 1.0F), position);
}

[[kernel]] void imaging_structure_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> tensor [[texture(1)]], constant float2& deviation [[buffer(0)]]) {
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
