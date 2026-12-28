#include <metal_stdlib>

#include "aperture.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "lens.h"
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

INSTANTIATE("eye_spread", kernel, point_spread, Eye_spread);
INSTANTIATE("defocus_spread", kernel, point_spread, Defocus_spread);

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

// --- [DIFFRACTION]

[[kernel]] void imaging_diffraction_pupil(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_diffraction& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Lens_glass glass = record.glass;
    const metal_iris_parameters iris = with<&metal_iris_parameters::squeeze>(metal_iris_parameters(record.iris), 1.0F);
    const float side = float(output.get_width());
    const float width = 2.0F * iris.circumradius / side;
    const float2 offset = shading::sample_position(position) - 0.5F * side;
    const float2 outline = iris_outline(iris)(offset);
    const auto drawn = [&] {
        const float2 extent = float2(texture_extent(picture));
        return iris_channels(area_average(picture, shading::sample_position(position) / side * extent, extent / side).rgb).a;
    };
    const float light = (metal::is_null_texture(picture) ? 1.0F : drawn()) * glass_passed(glass, offset * width, outline.x * width, width);
    const float open = iris_weights(iris, 0.0F)(outline, 1.0F / width, 1.0F).a;
    const float wave = open * metal::sqrt(metal::max(light, 0.0F));
    output.write(float4(wave, 0.0F, wave * wave, 0.0F), position);
}

[[kernel]] void imaging_diffraction_transform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> waves [[texture(1)]],
    constant imaging_diffraction& record [[buffer(0)]],
    constant imaging_diffraction_axis& axis [[buffer(1)]]) {
    const uint2 at = grid_position();
    const uint count = waves.get_width();
    const float texel = 2.0F * record.iris.circumradius / (axis.squeeze * float(count));
    const float turns = airy_zero / (math_tau * imaging_diffraction(record).narrowest()) * texel * axis.spacing * (float(at.x) - axis.middle);
    const float3 sum = fold(Steps<uint(imaging_diffraction_pupil_limit)>(count), float3(0.0F), [&](const uint index, const float3 held) {
        const float4 wave = waves.read(uint2(index, at.y));
        const float turn = turns * (float(index) + 0.5F - 0.5F * float(count));
        return held + float3(complex_product(bearing(-math_tau * (turn - metal::rint(turn))), wave.xy), wave.z);
    });
    output.write(float4(sum / float(count), 0.0F), at.yx);
}

[[kernel]] void imaging_diffraction_star(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> waves [[texture(1)]],
    constant imaging_diffraction& record [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 lanes [[threads_per_threadgroup]]) {
    threadgroup Aperture_edge edges[iris_most_blades];
    const uint2 extent = texture_extent(output);
    const imaging_diffraction held = record;
    const Diffraction_spread spread{Spread_block{int(extent.x), int(extent.y), 0, 0}, held.iris, held.radius, held.dispersion, held.gamut};
    const Diffraction_aperture opening = Diffraction_aperture::of(spread);
    each_share<iris_most_blades>(opening.count / opening.symmetry_order, {lane, lanes.x * lanes.y}, [&](const uint index) { edges[index] = opening.edge(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint2 position = grid_position();
    const float2 offset = float2(int2(position) - point_spread_center(spread.block));
    output.write(metal::is_null_texture(waves) ? diffraction_intensity(spread, offset, opening, edges) : diffraction_intensity(held, offset, waves, extent), position);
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
        return cubic_bspline(image, (float2(position) + 0.5F) / float2(target) * float2(extent), extent != target);
    };
    const float4 blurred = upsample(coarse_convolved);
    output.write(metal::any(central_energy > 0.0F) ? metal::fma(central_energy, full_input.read(position) - upsample(coarse_input), blurred) : blurred, position);
}
