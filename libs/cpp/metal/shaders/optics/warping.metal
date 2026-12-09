#include "metal/shaders/optics/maps.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                       metal::texture2d<float, metal::access::read> input [[texture(1)]],
                       const device WarpedParameters& parameters [[buffer(0)]],
                       constant GridOrigin& origin [[buffer(1)]],
                       const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 destination = float2(output.get_width(), output.get_height());
    const float2 source = float2(input.get_width(), input.get_height());
    float4 sum = float4(0.0F);
    float4 total = float4(0.0F);
    const device uchar* record = records_after(parameters);
    for (uint index = 0; index < parameters.Samples; ++index) {
        const device uchar* const end = next_record(record);
        const device WarpSampleParameters& sample = parameters_of<WarpSampleParameters>(record);
        const device uchar* const maps = records_after(sample);
        const float4 gains = float4(sample.Gains);
        record = end;
        const bool4 weighted = gains != 0.0F;
        if (!metal::any(weighted)) {
            continue;
        }
        const Traced at = mapped(maps, end, float2(position) + 0.5F, destination, source);
        if (at.Coverage > 0.0F) {
            const float4 color = sampled_associated(input, at.Point, at.Map.Sampling, at.Map.Reach, at.Map.Across, at.Map.Down);
            sum += metal::select(float4(0.0F), gains * at.Coverage * color, weighted);
        }
        total += gains;
    }
    output.write(metal::select(sum / total, float4(0.0F), total == 0.0F), position);
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                       const device STMapParameters& parameters [[buffer(0)]],
                       constant GridOrigin& origin [[buffer(1)]],
                       const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 source = float2(parameters.Width, parameters.Height);
    const device uchar* const maps = records_after(parameters);
    const Traced at = mapped(maps + sizeof(StepHeader), next_record(maps), float2(position) + 0.5F, float2(output.get_width(), output.get_height()), source);
    output.write(float4(at.Point.x / source.x, 1.0F - at.Point.y / source.y, at.Coverage, at.Coverage), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant FittedEdges& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const ProjectionParameters lens = parameters.Lens;
    const float2 extent = extent_of(lens);
    const float along = float(position.x);
    const float2 pixel = position.y == 0 ? float2(0.0F, along) : position.y == 1 ? float2(extent.x, along) : position.y == 2 ? float2(along, 0.0F) : float2(along, extent.y);
    const float2 normalized = to_window(lens, window_of(lens), pixel) * float2(1.0F, -1.0F);
    const Optional<float2> point = lens.HasDistortion != 0 ? ideal(lens.Distortion, normalized) : Optional<float2>{normalized, true};
    output.write(along <= (position.y < 2 ? extent.y : extent.x) && point.HasValue ? float4(point.Value, -point.Value) : float4(INFINITY), position);
}
