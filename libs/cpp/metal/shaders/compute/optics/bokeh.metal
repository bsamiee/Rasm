#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bokeh_magnitude(Write output [[texture(0)]], Read radius [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(metal::abs(radius.read(position).r)), position);
}

[[kernel]] void bokeh_radii(Write output [[texture(0)]], Read radius [[texture(1)]], Read blurred [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float signed_radius = radius.read(position).r;
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), blurred.read(position).r), signed_radius)), position);
}

[[kernel]] void bokeh_gather(Write output [[texture(0)]],
                             Read source [[texture(1)]],
                             Read radii [[texture(2)]],
                             Read extremes [[texture(3)]],
                             constant rasm_metal_bokeh_gather_parameters& parameters [[buffer(0)]],
                             constant rasm_metal_grid_origin& origin [[buffer(1)]],
                             const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float own = metal::abs(radii.read(position).r);
    const float near = metal::max(0.0F, -extremes.read(uint2(0, 0)).r);
    const int2 reach = int2(metal::ceil(metal::min(metal::max(own, near), parameters.cap) * parameters.iris.circumradius * float2(1.0F / parameters.iris.squeeze, 1.0F)));
    float4 sum = float4(0.0F);
    float4 total = float4(0.0F);
    for (int down = -reach.y; down <= reach.y; ++down) {
        for (int across = -reach.x; across <= reach.x; ++across) {
            const int2 at = int2(position) + int2(across, down);
            const float4 weights = iris_tap(parameters.iris, parameters.fringe, iris_outline(parameters.iris, -float2(across, down)), metal::abs(metal::min(clamped(radii, at).r, own)));
            if (metal::any(weights > 0.0F)) {
                sum += metal::select(float4(0.0F), weights * clamped(source, at), weights > 0.0F);
            }
            total += weights;
        }
    }
    output.write(metal::any(total > 0.0F) ? sum / metal::max(total, float4(FLT_MIN)) : clamped(source, int2(position)), position);
}

[[kernel]] void spread_bokeh(Write output [[texture(0)]], constant rasm_metal_spread_bokeh_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 outline = iris_outline(parameters.iris, float2(int2(position) - int2(uint2(output.get_width(), output.get_height())) / 2));
    const float4 radii = float4(parameters.radii);
    output.write(float4(iris_tap(parameters.iris, parameters.fringe, outline, radii.r).r,
                        iris_tap(parameters.iris, parameters.fringe, outline, radii.g).g,
                        iris_tap(parameters.iris, parameters.fringe, outline, radii.b).b,
                        iris_tap(parameters.iris, parameters.fringe, outline, radii.a).a),
                 position);
}
