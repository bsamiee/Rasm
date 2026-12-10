#include "metal/shaders/compute/optics/maps.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                       metal::texture2d<float, metal::access::read> input [[texture(1)]],
                       const device uchar* const buffer [[buffer(0)]],
                       constant rasm_metal_grid_origin& origin [[buffer(1)]],
                       const uint2 within [[thread_position_in_grid]]) {
    const Warped_parameters parameters = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float2 destination = float2(output.get_width(), output.get_height());
    const float2 source = float2(input.get_width(), input.get_height());
    float4 sum = float4(0.0F);
    float4 total = float4(0.0F);
    const device uchar* record = step_after<Warped_parameters>(buffer);
    for (uint index = 0; index < parameters.samples; ++index) {
        const device uchar* const end = next_record(record);
        const Warp_sample_parameters sample = parameters_of<Warp_sample_parameters>(record);
        const device uchar* const maps = payload_after<Warp_sample_parameters>(record);
        const float4 gains = float4(sample.gains);
        record = end;
        const bool4 weighted = gains != 0.0F;
        if (!metal::any(weighted)) {
            continue;
        }
        const Traced at = mapped(maps, end, float2(position) + 0.5F, destination, source);
        if (at.coverage > 0.0F) {
            const float4 color = sampled_associated(input, at.point, at.map.sampling, at.map.reach, at.map.across, at.map.down);
            sum += metal::select(float4(0.0F), gains * at.coverage * color, weighted);
        }
        total += gains;
    }
    output.write(metal::select(sum / total, float4(0.0F), total == 0.0F), position);
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                       const device uchar* const buffer [[buffer(0)]],
                       constant rasm_metal_grid_origin& origin [[buffer(1)]],
                       const uint2 within [[thread_position_in_grid]]) {
    const St_map_parameters parameters = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float2 source = float2(parameters.width, parameters.height);
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const Traced at = mapped(maps + sizeof(rasm_metal_step_header), next_record(maps), float2(position) + 0.5F, float2(output.get_width(), output.get_height()), source);
    output.write(float4(at.point.x / source.x, 1.0F - at.point.y / source.y, at.coverage, at.coverage), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_projection_parameters lens = parameters.lens;
    const float2 extent = extent_of(lens);
    const float along = float(position.x);
    const float2 pixel = position.y == 0 ? float2(0.0F, along) : position.y == 1 ? float2(extent.x, along) : position.y == 2 ? float2(along, 0.0F) : float2(along, extent.y);
    const float2 normalized = to_window(lens, window_of(lens), pixel) * float2(1.0F, -1.0F);
    const Optional<float2> point = lens.has_distortion != 0 ? ideal(lens.distortion, normalized) : Optional<float2>{normalized, true};
    output.write(along <= (position.y < 2 ? extent.y : extent.x) && point.has_value ? float4(point.value, -point.value) : float4(INFINITY), position);
}
