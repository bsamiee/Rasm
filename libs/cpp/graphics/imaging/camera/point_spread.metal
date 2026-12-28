#include <metal_stdlib>

#include "graphics/shading/aperture.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "point_spread.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RASTERIZATION]

template <typename Spread>
[[kernel]] void point_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Spread& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Spread spread = record;
    const int2 at = int2(position) + int2(spread.block.left, spread.block.top);
    const bool inside = metal::all(at >= 0 && at < int2(spread.block.width, spread.block.height));
    output.write(inside ? spread(float2(at - point_spread_center(spread.block))) : float4(0.0F), position);
}

INSTANTIATE_KERNEL("eye_spread", point_spread, Eye_spread);
INSTANTIATE_KERNEL("defocus_spread", point_spread, Defocus_spread);

[[kernel]] void diffraction_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Diffraction_spread& record [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 lanes [[threads_per_threadgroup]]) {
    threadgroup Aperture_edge edges[iris_most_blades];
    const Diffraction_aperture pupil = Diffraction_aperture::of(record);
    each_share<iris_most_blades>(pupil.count / pupil.symmetry_order, {lane, lanes.x * lanes.y}, [&](const uint index) { edges[index] = pupil.edge(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint2 position = grid_position();
    const int2 at = int2(position) + int2(record.block.left, record.block.top);
    const bool inside = metal::all(at >= 0 && at < int2(record.block.width, record.block.height));
    output.write(inside ? diffraction_intensity(record, float2(at - point_spread_center(record.block)), pupil, edges) : float4(0.0F), position);
}

// --- [RECONSTRUCTION]

[[kernel]] void spread_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> full_input [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse_input [[texture(2)]],
    metal::texture2d<float, metal::access::sample> coarse_convolved [[texture(3)]],
    metal::texture2d<float, metal::access::read> spread [[texture(4)]],
    metal::texture2d<float, metal::access::read> mean [[texture(5)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(spread);
    const float4 total = mean.read(uint2(0U)) * (float(size.x) * float(size.y));
    const float4 central_energy = metal::saturate(safe_div(spread.read(size / 2U), total));
    const uint2 target = texture_extent(output);
    const auto upsample = [&](const metal::texture2d<float, metal::access::sample> image) {
        const uint2 extent = texture_extent(image);
        return cubic_bspline_pixel(image, (float2(position) + 0.5F) / float2(target) * float2(extent), extent != target);
    };
    const float4 blurred = upsample(coarse_convolved);
    output.write(metal::any(central_energy > 0.0F) ? metal::fma(central_energy, full_input.read(position) - upsample(coarse_input), blurred) : blurred, position);
}
