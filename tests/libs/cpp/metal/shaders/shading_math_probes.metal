#include "metal/shaders/shared/distortion.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shading_sample_input {
    packed_float2 point;
    rasm_metal_sampling_code sampling;
    rasm_metal_wrap_mode_code wrap;
    int32_t reach;
} shading_sample_input;

static_assert(sizeof(shading_sample_input) == 20 && alignof(shading_sample_input) == 4);
static_assert(__builtin_offsetof(shading_sample_input, sampling) == 8 && __builtin_offsetof(shading_sample_input, wrap) == 12 && __builtin_offsetof(shading_sample_input, reach) == 16);

static_assert(sizeof(packed_float2) == 8 && alignof(packed_float2) == 4);
static_assert(sizeof(packed_float3) == 12 && alignof(packed_float3) == 4);
static_assert(sizeof(packed_float4) == 16 && alignof(packed_float4) == 4);
static_assert(sizeof(rasm_metal_table_texture) == 8 && alignof(rasm_metal_table_texture) == 8);
static_assert(sizeof(rasm_metal_packed_float3x2) == 24 && alignof(rasm_metal_packed_float3x2) == 4);
static_assert(sizeof(rasm_metal_packed_float3x3) == 36 && alignof(rasm_metal_packed_float3x3) == 4);
static_assert(__builtin_offsetof(rasm_metal_packed_float3x3, c1) == 12 && __builtin_offsetof(rasm_metal_packed_float3x3, c2) == 24);
static_assert(sizeof(rasm_metal_packed_float4x4) == 64 && alignof(rasm_metal_packed_float4x4) == 4);
static_assert(sizeof(rasm_metal_step_header) == 16 && alignof(rasm_metal_step_header) == 4 && __builtin_offsetof(rasm_metal_step_header, reserved) == 4);
static_assert(sizeof(rasm_metal_grid_origin) == 8 && alignof(rasm_metal_grid_origin) == 4 && __builtin_offsetof(rasm_metal_grid_origin, y) == 4);
static_assert(sizeof(rasm_metal_step_window) == 8 && alignof(rasm_metal_step_window) == 4 && __builtin_offsetof(rasm_metal_step_window, end) == 4);
static_assert(sizeof(rasm_metal_seed_parameters) == 12 && alignof(rasm_metal_seed_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_seed_parameters, period) == 4 && __builtin_offsetof(rasm_metal_seed_parameters, stream) == 8);
static_assert(sizeof(rasm_metal_field_program_parameters) == 8 && alignof(rasm_metal_field_program_parameters) == 4 && __builtin_offsetof(rasm_metal_field_program_parameters, depth) == 4);
static_assert(sizeof(rasm_metal_field_instruction_parameters) == 60 && alignof(rasm_metal_field_instruction_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_field_instruction_parameters, frame) == 4 && __builtin_offsetof(rasm_metal_field_instruction_parameters, first) == 28
              && __builtin_offsetof(rasm_metal_field_instruction_parameters, second) == 44);
static_assert(sizeof(rasm_metal_focus_parameters) == 20 && alignof(rasm_metal_focus_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_focus_parameters, feather) == 8 && __builtin_offsetof(rasm_metal_focus_parameters, power) == 12
              && __builtin_offsetof(rasm_metal_focus_parameters, cap) == 16);
static_assert(sizeof(rasm_metal_lens_distortion_parameters) == 24 && alignof(rasm_metal_lens_distortion_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_lens_distortion_parameters, k2) == 4 && __builtin_offsetof(rasm_metal_lens_distortion_parameters, p1) == 8
              && __builtin_offsetof(rasm_metal_lens_distortion_parameters, p2) == 12 && __builtin_offsetof(rasm_metal_lens_distortion_parameters, k3) == 16
              && __builtin_offsetof(rasm_metal_lens_distortion_parameters, fold) == 20);
static_assert(sizeof(rasm_metal_projection_parameters) == 88 && alignof(rasm_metal_projection_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, upright) == 4 && __builtin_offsetof(rasm_metal_projection_parameters, width) == 8
              && __builtin_offsetof(rasm_metal_projection_parameters, height) == 12 && __builtin_offsetof(rasm_metal_projection_parameters, across) == 16
              && __builtin_offsetof(rasm_metal_projection_parameters, down) == 20 && __builtin_offsetof(rasm_metal_projection_parameters, center) == 24
              && __builtin_offsetof(rasm_metal_projection_parameters, size) == 32 && __builtin_offsetof(rasm_metal_projection_parameters, has_distortion) == 40
              && __builtin_offsetof(rasm_metal_projection_parameters, distortion) == 44 && __builtin_offsetof(rasm_metal_projection_parameters, sweep) == 68
              && __builtin_offsetof(rasm_metal_projection_parameters, focal_ratio) == 72 && __builtin_offsetof(rasm_metal_projection_parameters, panini) == 76
              && __builtin_offsetof(rasm_metal_projection_parameters, alpha) == 84);
static_assert(sizeof(rasm_metal_camera_parameters) == 152 && alignof(rasm_metal_camera_parameters) == 4 && __builtin_offsetof(rasm_metal_camera_parameters, lens) == 64);
static_assert(sizeof(rasm_metal_iris_parameters) == 24 && alignof(rasm_metal_iris_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_iris_parameters, rotation) == 4 && __builtin_offsetof(rasm_metal_iris_parameters, roundness) == 8
              && __builtin_offsetof(rasm_metal_iris_parameters, obstruction) == 12 && __builtin_offsetof(rasm_metal_iris_parameters, squeeze) == 16
              && __builtin_offsetof(rasm_metal_iris_parameters, circumradius) == 20);
static_assert(sizeof(rasm_metal_bokeh_gather_parameters) == 32 && alignof(rasm_metal_bokeh_gather_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_bokeh_gather_parameters, fringe) == 24 && __builtin_offsetof(rasm_metal_bokeh_gather_parameters, cap) == 28);
static_assert(sizeof(rasm_metal_spread_bokeh_parameters) == 44 && alignof(rasm_metal_spread_bokeh_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_spread_bokeh_parameters, fringe) == 24 && __builtin_offsetof(rasm_metal_spread_bokeh_parameters, radii) == 28);
static_assert(sizeof(rasm_metal_octaves_parameters) == 12 && alignof(rasm_metal_octaves_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_octaves_parameters, roughness) == 4 && __builtin_offsetof(rasm_metal_octaves_parameters, lacunarity) == 8);
static_assert(sizeof(rasm_metal_noise_source_parameters) == 64 && alignof(rasm_metal_noise_source_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, scale_y) == 4 && __builtin_offsetof(rasm_metal_noise_source_parameters, drift_x) == 8
              && __builtin_offsetof(rasm_metal_noise_source_parameters, drift_y) == 12 && __builtin_offsetof(rasm_metal_noise_source_parameters, evolution) == 16
              && __builtin_offsetof(rasm_metal_noise_source_parameters, octaves) == 20 && __builtin_offsetof(rasm_metal_noise_source_parameters, distortion) == 32
              && __builtin_offsetof(rasm_metal_noise_source_parameters, first) == 36 && __builtin_offsetof(rasm_metal_noise_source_parameters, second) == 40
              && __builtin_offsetof(rasm_metal_noise_source_parameters, third) == 44 && __builtin_offsetof(rasm_metal_noise_source_parameters, basis) == 48
              && __builtin_offsetof(rasm_metal_noise_source_parameters, dimensions) == 52 && __builtin_offsetof(rasm_metal_noise_source_parameters, variant) == 56
              && __builtin_offsetof(rasm_metal_noise_source_parameters, profile) == 60);
static_assert(sizeof(rasm_metal_noise_parameters) == 100 && alignof(rasm_metal_noise_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_noise_parameters, frame) == 64 && __builtin_offsetof(rasm_metal_noise_parameters, seed) == 88);
static_assert(sizeof(rasm_metal_normals_parameters) == 20 && alignof(rasm_metal_normals_parameters) == 4);
static_assert(__builtin_offsetof(rasm_metal_normals_parameters, has_lines) == 12 && __builtin_offsetof(rasm_metal_normals_parameters, lines) == 16);
static_assert(sizeof(rasm_metal_tiled_parameters) == 48 && alignof(rasm_metal_tiled_parameters) == 8);
static_assert(__builtin_offsetof(rasm_metal_tiled_parameters, frame) == 8 && __builtin_offsetof(rasm_metal_tiled_parameters, has_seed) == 32
              && __builtin_offsetof(rasm_metal_tiled_parameters, seed) == 36);

#ifdef __METAL_VERSION__
using namespace metal;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bezier_probe(device packed_float2* output [[buffer(0)]], const device packed_float2* curves [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float2 p0 = float2(curves[4U * index]);
    const float2 p1 = float2(curves[4U * index + 1U]);
    const float2 p2 = float2(curves[4U * index + 2U]);
    const float2 p = float2(curves[4U * index + 3U]);
    output[index] = packed_float2(float(sq_bezier_winding(p0 - p, p1 - p, p2 - p)), sq_bezier_distance_sq(p, p0, p1, p2));
}

[[kernel]] void primitive_probe(device packed_float2* output [[buffer(0)]],
                                const device rasm_metal_field_instruction_parameters* instructions [[buffer(1)]],
                                const device packed_float2* points [[buffer(2)]],
                                uint index [[thread_position_in_grid]]) {
    const auto instruction = instructions[index];
    Field_sample stack[rasm_metal_field_limit_stack];
    const uint count = field_step(stack, 0U, instruction.code, float2(points[index]), float4(instruction.first), float4(instruction.second));
    const Field_sample field = stack[count - 1U];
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
    output[index * 2U] = packed_uint4(pcg3d(words.xyz), 0U);
    output[index * 2U + 1U] = packed_uint4(pcg4d(words));
}

[[kernel]] void quantile_probe(device packed_float2* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float p = inputs[index];
    output[index] = packed_float2(normal_quantile(p), normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p));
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
