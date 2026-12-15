#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/aperture.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/perceptual.h"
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

typedef struct shading_noise_input {
    rasm_metal_noise_source_parameters source;
    packed_float4 point;
    uint32_t field;
} shading_noise_input;

typedef struct shading_mix_input {
    packed_float4 from;
    packed_float4 to;
    float amount;
} shading_mix_input;

typedef struct shading_lens_input {
    packed_float2 point;
    float corner_radius;
    uint32_t continuous;
} shading_lens_input;

static_assert(sizeof(shading_noise_input) == 124 && alignof(shading_noise_input) == 4);
static_assert(sizeof(shading_mix_input) == 36 && alignof(shading_mix_input) == 4);
static_assert(sizeof(shading_lens_input) == 16 && alignof(shading_lens_input) == 4);
static_assert(sizeof(shading_sample_input) == 20 && alignof(shading_sample_input) == 4);

#ifdef __METAL_VERSION__

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bezier_probe(device packed_float2* output [[buffer(0)]], const device packed_float2* curves [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const metal::float3x2 curve = metal::float3x2(float2(curves[4U * index]), float2(curves[4U * index + 1U]), float2(curves[4U * index + 2U]));
    const float2 p = float2(curves[4U * index + 3U]);
    output[index] = packed_float2(float(sq_bezier_winding(curve, p)), sq_bezier_distance_sq(curve, p));
}

[[kernel]] void primitive_probe(device packed_float2* output [[buffer(0)]],
    const device rasm_metal_field_instruction_parameters* instructions [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const Field_sample field = field_composed(instructions[index], float2(points[index]), field_empty(), field_empty());
    output[index] = packed_float2(field.distance, field.width);
}

[[kernel]] void csg_probe(device packed_float2* output [[buffer(0)]],
    const device packed_float4* fields [[buffer(1)]],
    const device float* amount [[buffer(2)]],
    uint2 at [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]) {
    const float4 value = float4(fields[at.x]);
    const Field_sample a = {value.x, value.y};
    const Field_sample b = {value.z, value.w};
    const float k = amount[at.x];
    const Field_sample combined = at.y == 0U   ? field_inverted(a)
                                  : at.y == 1U ? field_union(a, b, k)
                                  : at.y == 2U ? field_difference(a, b, k)
                                  : at.y == 3U ? field_intersection(a, b, k)
                                               : field_morph(a, b, k);
    output[at.x * grid.y + at.y] = packed_float2(combined.distance, combined.width);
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
    uint2 at [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]) {
    const auto lens = lenses[at.x];
    const float2 point = float2(points[at.x]);
    const float2 mapped = at.y == 0U   ? distorted(lens, point)
                          : at.y == 1U ? undistorted(lens, point)
                          : at.y == 2U ? undistorted(lens, distorted(lens, point))
                                       : distorted(lens, undistorted(lens, point));
    output[at.x * grid.y + at.y] = packed_float4(mapped, float(present(mapped)), 0.0F);
}

[[kernel]] void projection_probe(device packed_float4* output [[buffer(0)]],
    const device rasm_metal_projection_parameters* lenses [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint2 at [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]) {
    const auto lens = lenses[at.x];
    const float2 pixel = float2(points[at.x]);
    const auto traced = [&] {
        const float3 direction = ray(lens, window_of(lens), pixel).direction;
        return float4(direction, float(present(direction)));
    };
    const auto placed = [&] {
        const auto onto = projected(lens, window_of(lens), projection_point(lens, pixel, 2.5F));
        return float4(onto.point, onto.depth, float(present(onto.point)));
    };
    const auto lit = [&] {
        const float light = illumination(lens, pixel);
        return float4(light, float(present(light)), 0.0F, 0.0F);
    };
    output[at.x * grid.y + at.y] = packed_float4(at.y == 0U ? traced() : at.y == 1U ? placed() : lit());
}

[[kernel]] void projected_probe(device packed_float4* output [[buffer(0)]],
    constant rasm_metal_projection_parameters& lens [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const auto result = projected(lens, window_of(lens), float4(views[index]).xyz);
    output[index] = packed_float4(result.point, result.depth, float(present(result.point)));
}

[[kernel]] void rotate_probe(
    device packed_float4* output [[buffer(0)]], constant rasm_metal_packed_quaternion& turn [[buffer(1)]], const device packed_float4* points [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(rotated(turn, float4(points[index]).xyz), 0.0F);
}

[[kernel]] void sample_probe(device packed_float4* output [[buffer(0)]],
    const device shading_sample_input* descriptors [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint2 at [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]) {
    const auto item = descriptors[at.x];
    output[at.x * grid.y + at.y] = packed_float4(at.y == 0U ? sampled(image, float2(item.point), item.sampling, item.reach, item.wrap, item.wrap)
                                                            : sampled_associated(image, float2(item.point), item.sampling, item.reach, item.wrap, item.wrap));
}

[[kernel]] void pcg_probe(device packed_uint4* output [[buffer(0)]], const device packed_uint4* inputs [[buffer(1)]], uint2 at [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
    const uint4 words = uint4(inputs[at.x]);
    output[at.x * grid.y + at.y] = packed_uint4(at.y == 0U ? uint4(pcg(words.xyz), 0U) : pcg(words));
}

[[kernel]] void quantile_probe(device packed_float2* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float p = inputs[index];
    output[index] = packed_float2(normal_quantile(p), normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p));
}

[[kernel]] void erfinv_probe(device float* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) { output[index] = erfinv(inputs[index]); }

[[kernel]] void association_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* inputs [[buffer(1)]], uint2 at [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
    const float4 stored = float4(inputs[at.x]);
    const half4 color = half4(stored);
    output[at.x * grid.y + at.y] = packed_float4(at.y == 0U ? float4(unpremultiply(color)) : at.y == 1U ? float4(premultiply(unpremultiply(color))) : unpremultiply_translucent(stored));
}

[[kernel]] void blend_alpha_probe(
    device packed_float4* output [[buffer(0)]], const device packed_float4* colors [[buffer(1)]], const device uint* modes [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const half4 back = half4(float4(colors[0]));
    const half4 front = half4(float4(colors[1]));
    output[index] = packed_float4(float4(blend_premultiplied(back, front, static_cast<Blending_mode_code>(modes[index]))));
}

[[kernel]] void spectral_probe(device packed_float4* output [[buffer(0)]], const device uint* materials [[buffer(1)]], uint2 at [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
    const Optical_material material = static_cast<Optical_material>(materials[at.x]);
    const auto ramp = [](const float2 position) { return metal::saturate(0.75F + position.x * 0.05F); };
    const auto colored = [&](const float2 position) {
        const float alpha = ramp(position);
        return float4(float3(0.25F, 0.5F, 0.75F) * alpha, alpha);
    };
    const auto neutral = [&](const float2 position) { return float4(float3(ramp(position)), 1.0F); };
    const Optical_refraction dispersive{packed_float3(0.6F, 0.0F, 0.8F), 12.0F, 1.5F, 5.0F, material};
    const Optical_refraction monochromatic{dispersive.normal, dispersive.depth, dispersive.base_ior, 0.0F, material};
    output[at.x * grid.y + at.y] = packed_float4(at.y == 0U   ? float4(sellmeier_ior(material, 0.4861F), sellmeier_ior(material, 0.5876F), sellmeier_ior(material, 0.6563F), 0.0F)
                                                 : at.y == 1U ? spectral_refraction(colored, float2(0.0F), dispersive)
                                                 : at.y == 2U ? spectral_refraction(neutral, float2(0.0F), dispersive)
                                                 : at.y == 3U ? spectral_refraction(colored, float2(0.0F), monochromatic)
                                                              : optical_frost(colored, float2(0.0F), 1.0F));
}

[[kernel]] void noise_probe(device float* output [[buffer(0)]], const device shading_noise_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    output[index] = noise_sample(item.source, float4(item.point), item.field).value;
}

[[kernel]] void perceptual_probe(device packed_float4* output [[buffer(0)]], const device shading_mix_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    output[index] = packed_float4(perceptual_mix(float4(item.from), float4(item.to), item.amount));
}

[[kernel]] void lens_probe(
    device packed_float4* output [[buffer(0)]], const device shading_lens_input* inputs [[buffer(1)]], constant float& reach [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    const Rounded_lens lens{float2(60.0F, 40.0F), item.corner_radius, 20.0F, item.continuous != 0U};
    const auto surface = [&](const float2 at) { return convex_lens_surface(lens, lens.contour(at), 1.0F); };
    const auto fall = [&](const float2 step) { return (surface(float2(item.point) - step).height - surface(float2(item.point) + step).height) / (2.0F * reach); };
    const float3 normal = surface(float2(item.point)).normal;
    output[index] = packed_float4(float4(normal.xy / normal.z, fall(float2(reach, 0.0F)), fall(float2(0.0F, reach))));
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
