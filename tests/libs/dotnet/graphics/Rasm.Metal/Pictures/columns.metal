#include "columns.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void column_sums(metal::texture2d<float, metal::access::write> peaks [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    device packed_float4* sums [[buffer(0)]],
    constant column_sums_parameters& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Steps<grid_longest_side> rows(input.get_height());
    const auto texel = [&](const uint row) { return input.read(uint2(position.x, row)); };
    const float4 sum = fold(rows, float4(0.0F), [&](const uint row, const float4 held) { return held + settings.weights.read(uint2(row, 0U)).r * texel(row); });
    sums[position.x] = packed_float4(settings.lift + settings.gain * sum);
    peaks.write(fold(rows, float4(0.0F), [&](const uint row, const float4 held) { return metal::max(held, texel(row)); }), position);
}

[[kernel]] void column_gains(device packed_float4* rows [[buffer(0)]], constant column_gains_parameters& settings [[buffer(1)]]) {
    const uint index = grid_index().x;
    rows[index] = packed_float4(settings.gain * float4(rows[index]));
}

[[kernel]] void column_pairs(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device packed_float4* before [[buffer(0)]], const device packed_float4* after [[buffer(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(float4(before[position.x]).rg, float4(after[position.x]).rg), position);
}

[[kernel]] void color_volume(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant color_volume_parameters& settings [[buffer(0)]]) {
    const uint3 cell = grid_index();
    output.write(float4(settings.origin) + float4(float3(cell), 0.0F), cell);
}

[[kernel]] void volume_slice(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant volume_slice_parameters& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(settings.volume.read(uint3(position, settings.depth)), position);
}

[[stitchable]] auto color_rotation(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(parameters_of<color_rotation_parameters>(step).gain * color.gbr, color.a);
}
