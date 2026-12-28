#include <metal_stdlib>

#include "aperture.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "lens.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(lens_opening_group, lens_opening_group, 1)]] void imaging_lens_opening(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Lens_pupil& pupil [[buffer(0)]],
    constant Lens_glass& glass [[buffer(1)]],
    const uint2 position [[thread_position_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint across = uint(lens_opening_side) / uint(lens_opening_group);
    threadgroup metal::float2x4 subtotals[group_waves];
    threadgroup metal::float2x4 whole;
    const metal_iris_parameters iris = pupil.iris;
    const Lens_glass held = glass;
    const Iris_boundary boundary = iris_radius(iris);
    const float width = 2.0F * iris.circumradius / float(lens_opening_side);
    const auto texel_of = [&](const uint part) { return position * across + uint2(part % across, part / across); };
    const auto passed = [&](const uint part) {
        const float2 point = (float2(texel_of(part)) + 0.5F) * width - iris.circumradius;
        const float rim = boundary.outline(point).x;
        const auto drawn = [&] {
            const float2 extent = float2(texture_extent(picture));
            const float3 light = area_average(picture, (float2(texel_of(part)) + 0.5F) / float(lens_opening_side) * extent, extent / float(lens_opening_side)).rgb;
            return iris_channels(light);
        };
        const float4 light = (metal::is_null_texture(picture) ? float4(1.0F) : drawn()) * glass_passed(held, point, rim, width);
        return metal::float2x4(light, float4(float(rim <= 1.0F && rim >= iris.obstruction)));
    };
    const metal::array<metal::float2x4, across * across> parts{{passed(0U), passed(1U), passed(2U), passed(3U)}};
    const auto inside = [&](const uint part) { return metal::float2x4(parts[part][0] * parts[part][1], parts[part][1]); };
    const metal::float2x4 sum = group_reduced(
        inside(0U) + inside(1U) + inside(2U) + inside(3U),
        metal::float2x4(0.0F),
        subtotals,
        whole,
        {wave, waves},
        [](const metal::float2x4 share) { return metal::float2x4(metal::simd_sum(share[0]), metal::simd_sum(share[1])); },
        [](const metal::float2x4 left, const metal::float2x4 right) { return left + right; });
    const float4 mean = safe_div(sum[0], sum[1], float4(1.0F));
    each(Steps<across * across>(), [&](const uint part) { output.write(safe_div(parts[part][0], mean, float4(1.0F)), texel_of(part)); });
}
