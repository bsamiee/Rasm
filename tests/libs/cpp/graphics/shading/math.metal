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

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shading_csg_case : uint32_t { shading_csg_case_inverted, shading_csg_case_union, shading_csg_case_difference, shading_csg_case_intersection, shading_csg_case_morph } shading_csg_case;

typedef enum shading_distortion_case : uint32_t {
    shading_distortion_case_distorted,
    shading_distortion_case_undistorted,
    shading_distortion_case_round_trip,
    shading_distortion_case_inverse_round_trip
} shading_distortion_case;

typedef enum shading_projection_case : uint32_t { shading_projection_case_traced, shading_projection_case_placed, shading_projection_case_lit } shading_projection_case;

typedef enum shading_sample_case : uint32_t { shading_sample_case_straight, shading_sample_case_associated } shading_sample_case;

typedef enum shading_pcg_case : uint32_t { shading_pcg_case_three, shading_pcg_case_four } shading_pcg_case;

typedef enum shading_association_case : uint32_t { shading_association_case_unpremultiplied, shading_association_case_repremultiplied, shading_association_case_translucent } shading_association_case;

typedef enum shading_spectral_case : uint32_t {
    shading_spectral_case_indices,
    shading_spectral_case_colored,
    shading_spectral_case_neutral,
    shading_spectral_case_monochromatic,
    shading_spectral_case_frost
} shading_spectral_case;

#ifdef __METAL_VERSION__

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint probe_case [[function_constant(0)]];
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shading_sample_input {
    packed_float2 point;
    metal_sampling_code sampling;
    metal_wrap_mode_code wrap;
    int32_t reach;
} shading_sample_input;

typedef struct shading_noise_input {
    metal_noise_source_parameters source;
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
    const device metal_field_instruction_parameters* instructions [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const Field_sample field = field_composed(instructions[index], float2(points[index]), field_empty(), field_empty());
    output[index] = packed_float2(field.distance, field.width);
}

[[kernel]] void csg_probe(
    device packed_float2* output [[buffer(0)]], const device packed_float4* fields [[buffer(1)]], const device float* amount [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 value = float4(fields[index]);
    const Field_sample a = {value.x, value.y};
    const Field_sample b = {value.z, value.w};
    const float k = amount[index];
    const Field_sample combined = [&]() -> Field_sample {
        switch (shading_csg_case(probe_case)) {
        case shading_csg_case_inverted:
            return field_inverted(a);
        case shading_csg_case_union:
            return field_union(a, b, k);
        case shading_csg_case_difference:
            return field_difference(a, b, k);
        case shading_csg_case_intersection:
            return field_intersection(a, b, k);
        case shading_csg_case_morph:
            return field_morph(a, b, k);
        }
    }();
    output[index] = packed_float2(combined.distance, combined.width);
}

[[kernel]] void field_vm_probe(device packed_float2* output [[buffer(0)]],
    const device uchar* records [[buffer(1)]],
    constant metal_field_program_parameters& program [[buffer(2)]],
    const device packed_float2* points [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const auto sample = field_sample(records, program, float2(points[index]));
    output[index] = packed_float2(sample.distance, sample.width);
}

[[kernel]] void spot_probe(device packed_float2* output [[buffer(0)]], constant uint& side [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const uint count = side * side;
    const uint cell = index % count;
    const float2 pixel = float2(cell % side, cell / side) + 0.5F;
    const auto code = static_cast<metal_spot_function_code>(index / count);
    const float step = 1.0F / float(side);
    const metal_packed_float3x2 screen = {{packed_float2(step, 0.0F), packed_float2(0.0F, step), packed_float2(0.0F)}};
    output[index] = packed_float2(spot_threshold(code, pixel * step), spot_coverage(code, pixel, 0.55F, screen, 0.1F));
}

[[kernel]] void optical_probe(device float* output [[buffer(0)]], const device float* depths [[buffer(1)]], uint index [[thread_position_in_grid]]) { output[index] = optical_coverage(depths[index]); }

[[kernel]] void distortion_probe(device packed_float4* output [[buffer(0)]],
    const device metal_lens_distortion_parameters* lenses [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const auto lens = lenses[index];
    const float2 point = float2(points[index]);
    const float2 mapped = [&]() -> float2 {
        switch (shading_distortion_case(probe_case)) {
        case shading_distortion_case_distorted:
            return distorted(lens, point);
        case shading_distortion_case_undistorted:
            return undistorted(lens, point);
        case shading_distortion_case_round_trip:
            return undistorted(lens, distorted(lens, point));
        case shading_distortion_case_inverse_round_trip:
            return distorted(lens, undistorted(lens, point));
        }
    }();
    output[index] = packed_float4(mapped, float(present(mapped)), 0.0F);
}

[[kernel]] void projection_probe(device packed_float4* output [[buffer(0)]],
    const device metal_projection_parameters* lenses [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const auto lens = lenses[index];
    const float2 pixel = float2(points[index]);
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
    const float4 read = [&]() -> float4 {
        switch (shading_projection_case(probe_case)) {
        case shading_projection_case_traced:
            return traced();
        case shading_projection_case_placed:
            return placed();
        case shading_projection_case_lit:
            return lit();
        }
    }();
    output[index] = packed_float4(read);
}

[[kernel]] void projected_probe(
    device packed_float4* output [[buffer(0)]], constant metal_projection_parameters& lens [[buffer(1)]], const device packed_float4* views [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const auto result = projected(lens, window_of(lens), float4(views[index]).xyz);
    output[index] = packed_float4(result.point, result.depth, float(present(result.point)));
}

[[kernel]] void rotate_probe(
    device packed_float4* output [[buffer(0)]], constant metal_packed_quaternion& turn [[buffer(1)]], const device packed_float4* points [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(rotated(turn, float4(points[index]).xyz), 0.0F);
}

[[kernel]] void sample_probe(device packed_float4* output [[buffer(0)]],
    const device shading_sample_input* descriptors [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const auto item = descriptors[index];
    output[index] = packed_float4(shading_sample_case(probe_case) == shading_sample_case_straight ? sampled(image, float2(item.point), item.sampling, item.reach, item.wrap, item.wrap)
                                                                                                  : sampled_associated(image, float2(item.point), item.sampling, item.reach, item.wrap, item.wrap));
}

[[kernel]] void pcg_probe(device packed_uint4* output [[buffer(0)]], const device packed_uint4* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const uint4 words = uint4(inputs[index]);
    output[index] = packed_uint4(shading_pcg_case(probe_case) == shading_pcg_case_three ? uint4(pcg(words.xyz), 0U) : pcg(words));
}

[[kernel]] void quantile_probe(device packed_float2* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float p = inputs[index];
    output[index] = packed_float2(normal_quantile(p), normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p));
}

[[kernel]] void erfinv_probe(device float* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) { output[index] = erfinv(inputs[index]); }

[[kernel]] void association_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float4 stored = float4(inputs[index]);
    const half4 color = half4(stored);
    const float4 associated = [&]() -> float4 {
        switch (shading_association_case(probe_case)) {
        case shading_association_case_unpremultiplied:
            return float4(unpremultiply(color));
        case shading_association_case_repremultiplied:
            return float4(premultiply(unpremultiply(color)));
        case shading_association_case_translucent:
            return unpremultiply_translucent(stored);
        }
    }();
    output[index] = packed_float4(associated);
}

[[kernel]] void blend_alpha_probe(
    device packed_float4* output [[buffer(0)]], const device packed_float4* colors [[buffer(1)]], const device uint* modes [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const half4 back = half4(float4(colors[index * 2U]));
    const half4 front = half4(float4(colors[index * 2U + 1U]));
    output[index] = packed_float4(float4(blend_premultiplied(back, front, static_cast<Blending_mode_code>(modes[0]))));
}

[[kernel]] void spectral_probe(device packed_float4* output [[buffer(0)]], const device uint* materials [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const metal_optical_material material = static_cast<metal_optical_material>(materials[index]);
    const auto ramp = [](const float2 position) { return metal::saturate(0.75F + position.x * 0.05F); };
    const auto colored = [&](const float2 position) {
        const float alpha = ramp(position);
        return float4(float3(0.25F, 0.5F, 0.75F) * alpha, alpha);
    };
    const auto neutral = [&](const float2 position) { return float4(float3(ramp(position)), 1.0F); };
    const Optical_refraction dispersive{packed_float3(0.6F, 0.0F, 0.8F), 12.0F, 1.5F, 5.0F, material};
    const Optical_refraction monochromatic{dispersive.normal, dispersive.depth, dispersive.base_ior, 0.0F, material};
    const float4 measured = [&]() -> float4 {
        switch (shading_spectral_case(probe_case)) {
        case shading_spectral_case_indices:
            return float4(sellmeier_ior(material, 0.4861F), sellmeier_ior(material, 0.5876F), sellmeier_ior(material, 0.6563F), 0.0F);
        case shading_spectral_case_colored:
            return spectral_refraction(colored, float2(0.0F), dispersive);
        case shading_spectral_case_neutral:
            return spectral_refraction(neutral, float2(0.0F), dispersive);
        case shading_spectral_case_monochromatic:
            return spectral_refraction(colored, float2(0.0F), monochromatic);
        case shading_spectral_case_frost:
            return optical_frost([](const float2 p) { return float4(p, metal::dot(p, p), 1.0F); }, float2(0.0F), 1.0F);
        }
    }();
    output[index] = packed_float4(measured);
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
    const auto height = [&](const float2 at) {
        const float distance = sdf_shape_distance(at, lens.half_size, float4(item.corner_radius), lens.continuous);
        const float radial = metal::smoothstep(-item.corner_radius, 0.0F, distance);
        return lens.thickness * metal::sqrt(1.0F - radial * radial);
    };
    const auto fall = [&](const float2 step) { return (height(float2(item.point) - step) - height(float2(item.point) + step)) / (2.0F * reach); };
    const float3 normal = convex_lens_surface(lens, lens.contour(float2(item.point)), 1.0F).normal;
    output[index] = packed_float4(float4(normal.xy / normal.z, fall(float2(reach, 0.0F)), fall(float2(0.0F, reach))));
}

[[kernel]] void unit_draws_probe(device float* output [[buffer(0)]], const device uint* words [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = unit_draws(uint2(words[index], 0U)).x;
}

[[kernel]] void iris_probe(device float* output [[buffer(0)]],
    constant metal_iris_parameters& iris [[buffer(1)]],
    constant float& radius [[buffer(2)]],
    const device packed_float4* boxes [[buffer(3)]],
    metal_table_texture rule [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    output[index] = iris_mass(iris, radius, 0.0F, float4(boxes[index]), rule);
}
#endif
