#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/scatter.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void distance(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const rasm_metal_field_program_parameters program = *reinterpret_cast<const device rasm_metal_field_program_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const Field_sample field = field_sample(step_after<rasm_metal_field_program_parameters>(buffer), program, float2(position));
    output.write(float4(field.distance, field.width, 0.0F, 1.0F), position);
}

[[kernel]] void focus(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const rasm_metal_focus_parameters parameters = *reinterpret_cast<const device rasm_metal_focus_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float reach = metal::saturate(field_sample(step_after<rasm_metal_focus_parameters>(buffer), parameters.program, float2(position)).distance / parameters.feather);
    output.write(float4(float3(parameters.cap * metal::fast::powr(metal::max(reach, FLT_MIN), float(parameters.power))), 1.0F), position);
}

[[kernel]] void scatter_coverage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant rasm_metal_scatter_coverage_parameters& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    output.write(float4(float3(scatter_covered(parameters.scatter, parameters.softness, pixel_offset(position, extent) * pixel, pixel, varied_across(extent))), 1.0F), position);
}
