#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/aperture.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/projections.h"
#include "graphics/vector/bezier.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shading_sample_input {
    packed_float2 point;
    rasm_metal_sampling_code sampling;
    rasm_metal_wrap_mode_code wrap;
    int32_t reach;
} shading_sample_input;

static_assert(sizeof(shading_sample_input) == 20);
static_assert(alignof(shading_sample_input) == 4);
static_assert(__builtin_offsetof(shading_sample_input, sampling) == 8);
static_assert(__builtin_offsetof(shading_sample_input, wrap) == 12);
static_assert(__builtin_offsetof(shading_sample_input, reach) == 16);

#ifdef __METAL_VERSION__
using namespace metal;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bezier_probe(device packed_float2* output [[buffer(0)]], const device packed_float2* curves [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float3x2 curve = float3x2(float2(curves[4U * index]), float2(curves[4U * index + 1U]), float2(curves[4U * index + 2U]));
    const float2 p = float2(curves[4U * index + 3U]);
    output[index] = packed_float2(float(sq_bezier_winding(curve, p)), sq_bezier_distance_sq(curve, p));
}

[[kernel]] void primitive_probe(device packed_float2* output [[buffer(0)]],
                                const device rasm_metal_field_instruction_parameters* instructions [[buffer(1)]],
                                const device packed_float2* points [[buffer(2)]],
                                uint index [[thread_position_in_grid]]) {
    const auto instruction = instructions[index];
    const Field_sample field = field_primitive(instruction.code, float2(points[index]), float4(instruction.first), float4(instruction.second));
    output[index] = packed_float2(field.distance, field.width);
}

[[kernel]] void
csg_probe(device packed_float2* output [[buffer(0)]], const device packed_float4* fields [[buffer(1)]], const device float* amount [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 value = float4(fields[index]);
    const Field_sample a = {value.x, value.y};
    const Field_sample b = {value.z, value.w};
    const auto inverted = field_inverted(a);
    const auto united = field_union(a, b, amount[index]);
    const auto different = field_difference(a, b, amount[index]);
    const auto intersected = field_intersection(a, b, amount[index]);
    const auto morphed = field_morph(a, b, amount[index]);
    output[index * 5U] = packed_float2(inverted.distance, inverted.width);
    output[index * 5U + 1U] = packed_float2(united.distance, united.width);
    output[index * 5U + 2U] = packed_float2(different.distance, different.width);
    output[index * 5U + 3U] = packed_float2(intersected.distance, intersected.width);
    output[index * 5U + 4U] = packed_float2(morphed.distance, morphed.width);
}

[[kernel]] void field_vm_probe(device packed_float2* output [[buffer(0)]],
                               const device uchar* records [[buffer(1)]],
                               constant rasm_metal_field_program_parameters& program [[buffer(2)]],
                               const device packed_float2* points [[buffer(3)]],
                               uint index [[thread_position_in_grid]]) {
    const auto sample = field_sample(records, program, float2(points[index]));
    output[index] = packed_float2(sample.distance, sample.width);
}

[[kernel]] void spot_probe(device packed_float2* output [[buffer(0)]], constant uint& side [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const uint count = side * side;
    const uint cell = index % count;
    const float2 pixel = float2(cell % side, cell / side) + 0.5F;
    const auto code = static_cast<rasm_metal_spot_function_code>(index / count);
    const float step = 1.0F / float(side);
    const rasm_metal_packed_float3x2 screen = {{packed_float2(step, 0.0F), packed_float2(0.0F, step), packed_float2(0.0F)}};
    output[index] = packed_float2(spot_threshold(code, pixel * step), spot_coverage(code, pixel, 0.55F, screen, 0.1F));
}

[[kernel]] void optical_probe(device float* output [[buffer(0)]], const device float* depths [[buffer(1)]], uint index [[thread_position_in_grid]]) { output[index] = optical_coverage(depths[index]); }

[[kernel]] void distortion_probe(device packed_float4* output [[buffer(0)]],
                                 const device rasm_metal_lens_distortion_parameters* lenses [[buffer(1)]],
                                 const device packed_float2* points [[buffer(2)]],
                                 uint index [[thread_position_in_grid]]) {
    const auto lens = lenses[index];
    const float2 point = float2(points[index]);
    const auto forward = distorted(lens, point);
    const auto inverse = ideal(lens, point);
    const auto a = ideal(lens, forward.value);
    const auto b = distorted(lens, inverse.value);
    output[4U * index] = packed_float4(forward.value, float(forward.has_value), 0.0F);
    output[4U * index + 1U] = packed_float4(inverse.value, float(inverse.has_value), 0.0F);
    output[4U * index + 2U] = packed_float4(a.value, float(a.has_value), 0.0F);
    output[4U * index + 3U] = packed_float4(b.value, float(b.has_value), 0.0F);
}

[[kernel]] void projection_probe(device packed_float4* output [[buffer(0)]],
                                 const device rasm_metal_projection_parameters* lenses [[buffer(1)]],
                                 const device packed_float2* points [[buffer(2)]],
                                 uint index [[thread_position_in_grid]]) {
    const auto lens = lenses[index];
    const float2 pixel = float2(points[index]);
    const auto traced = ray(lens, window_of(lens), pixel);
    const auto placed = projected(lens, window_of(lens), projection_point(lens, pixel, 2.5F));
    const auto lit = illumination(lens, pixel);
    output[3U * index] = packed_float4(traced.value.direction, float(traced.has_value));
    output[3U * index + 1U] = packed_float4(placed.value.point, placed.value.depth, float(placed.has_value));
    output[3U * index + 2U] = packed_float4(lit.value, float(lit.has_value), 0.0F, 0.0F);
}

[[kernel]] void projected_probe(device packed_float4* output [[buffer(0)]],
                                constant rasm_metal_projection_parameters& lens [[buffer(1)]],
                                const device packed_float4* views [[buffer(2)]],
                                uint index [[thread_position_in_grid]]) {
    const auto result = projected(lens, window_of(lens), float4(views[index]).xyz);
    output[index] = packed_float4(result.value.point, result.value.depth, float(result.has_value));
}

[[kernel]] void rotate_probe(device packed_float4* output [[buffer(0)]],
                             constant rasm_metal_packed_quaternion& turn [[buffer(1)]],
                             const device packed_float4* points [[buffer(2)]],
                             uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(rotated(turn, float4(points[index]).xyz), 0.0F);
}

[[kernel]] void sample_probe(device packed_float4* output [[buffer(0)]],
                             const device shading_sample_input* descriptors [[buffer(1)]],
                             texture2d<float, access::read> image [[texture(0)]],
                             uint index [[thread_position_in_grid]]) {
    const auto item = descriptors[index];
    output[2U * index] = packed_float4(sampled(image, float2(item.point), item.sampling, item.reach, item.wrap, item.wrap));
    output[2U * index + 1U] = packed_float4(sampled_associated(image, float2(item.point), item.sampling, item.reach, item.wrap, item.wrap));
}

[[kernel]] void pcg_probe(device packed_uint4* output [[buffer(0)]], const device packed_uint4* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const uint4 words = uint4(inputs[index]);
    output[index * 2U] = packed_uint4(pcg(words.xyz), 0U);
    output[index * 2U + 1U] = packed_uint4(pcg(words));
}

[[kernel]] void quantile_probe(device packed_float2* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float p = inputs[index];
    output[index] = packed_float2(normal_quantile(p), normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p));
}

[[kernel]] void erfinv_probe(device float* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) { output[index] = erfinv(inputs[index]); }

[[kernel]] void association_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const half4 color = half4(float4(inputs[index]));
    output[index * 3U] = packed_float4(float4(unpremultiply(color)));
    output[index * 3U + 1U] = packed_float4(float4(premultiply(unpremultiply(color))));
    output[index * 3U + 2U] = packed_float4(unpremultiply(float4(inputs[index]), Alpha_association::stored));
}

[[kernel]] void
blend_alpha_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* colors [[buffer(1)]], const device uint* modes [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const half4 back = half4(float4(colors[0]));
    const half4 front = half4(float4(colors[1]));
    output[index] = packed_float4(float4(blend_premultiplied(back, front, modes[index])));
}

[[kernel]] void spectral_probe(device packed_float4* output [[buffer(0)]], const device uint* materials [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const Optical_material material = static_cast<Optical_material>(materials[index]);
    const auto ramp = [](const float2 at) { return metal::saturate(0.75F + at.x * 0.05F); };
    const auto colored = [&](const float2 at) {
        const float alpha = ramp(at);
        return float4(float3(0.25F, 0.5F, 0.75F) * alpha, alpha);
    };
    const auto neutral = [&](const float2 at) { return float4(float3(ramp(at)), 1.0F); };
    const Optical_refraction dispersive{packed_float3(0.6F, 0.0F, 0.8F), 12.0F, 1.5F, 5.0F, material};
    const Optical_refraction monochromatic{dispersive.normal, dispersive.depth, dispersive.base_ior, 0.0F, material};
    output[index * 5U] = packed_float4(sellmeier_ior(material, 0.440F), sellmeier_ior(material, 0.550F), sellmeier_ior(material, 0.660F), fresnel_schlick(1.0F, 0.04F));
    output[index * 5U + 1U] = packed_float4(spectral_refraction(colored, float2(0.0F), dispersive));
    output[index * 5U + 2U] = packed_float4(spectral_refraction(neutral, float2(0.0F), dispersive));
    output[index * 5U + 3U] = packed_float4(spectral_refraction(colored, float2(0.0F), monochromatic));
    output[index * 5U + 4U] = packed_float4(optical_frost(colored, float2(0.0F), 1.0F));
}

[[kernel]] void unit_draws_probe(device float* output [[buffer(0)]], const device uint* words [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = unit_draws(uint2(words[index], 0U)).x;
}

[[kernel]] void iris_probe(device float* output [[buffer(0)]],
                           constant rasm_metal_iris_parameters& iris [[buffer(1)]],
                           constant float& radius [[buffer(2)]],
                           const device packed_float4* boxes [[buffer(3)]],
                           rasm_metal_table_texture rule [[texture(0)]],
                           uint index [[thread_position_in_grid]]) {
    output[index] = iris_mass(iris, radius, 0.0F, float4(boxes[index]), rule);
}
#endif
