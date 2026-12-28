#include <metal_stdlib>

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "shape_layers.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Shape_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 sampled = distances.read(position);
    const Shape_sample<float> field{sampled.x, sampled.y};
    const auto frame = transform(parameters.frame);
    const float2 point = frame * float3(shading::sample_position(position), 1.0F);
    const float2 coverage = shape_coverages(parameters, field, point, noise_footprint(frame));
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    output.write(shape_paint(coverage, fill, colors.read(uint2(0U))), position);
}

[[kernel]] void distance(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_field_program_parameters& program [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto field = shape_sample(Shape_program{step_after(program), program}, shading::sample_position(position));
    output.write(float4(field.distance, field.width, 0.0F, 1.0F), position);
}

[[kernel]] void focus(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_focus_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto defocus = [&] {
        const float distance = shape_sample(Shape_program{step_after(parameters), parameters.program}, shading::sample_position(position)).distance;
        const float reach = parameters.feather > 0.0F ? metal::saturate(distance / parameters.feather) : float(distance > 0.0F);
        return reach > 0.0F ? parameters.cap * metal::fast::powr(reach, float(parameters.power)) : 0.0F;
    };
    output.write(float4(float3(parameters.cap > 0.0F ? defocus() : 0.0F), 1.0F), position);
}
