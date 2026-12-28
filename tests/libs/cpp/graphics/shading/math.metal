#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint probe_case [[function_constant(0)]];
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shading_csg_case : uint32_t { shading_csg_case_inverted, shading_csg_case_union, shading_csg_case_difference, shading_csg_case_intersection, shading_csg_case_morph } shading_csg_case;

typedef enum shading_figure : uint32_t { shading_figure_box, shading_figure_disc, shading_figure_cross, shading_figure_ring } shading_figure;

typedef enum shading_distortion_case : uint32_t {
    shading_distortion_case_distorted,
    shading_distortion_case_undistorted,
    shading_distortion_case_round_trip,
    shading_distortion_case_inverse_round_trip
} shading_distortion_case;

typedef enum shading_projection_case : uint32_t { shading_projection_case_traced, shading_projection_case_placed, shading_projection_case_lit } shading_projection_case;

typedef enum shading_sample_case : uint32_t { shading_sample_case_straight, shading_sample_case_associated } shading_sample_case;

typedef enum shading_association_case : uint32_t { shading_association_case_unpremultiplied, shading_association_case_premultiplied, shading_association_case_associated } shading_association_case;

typedef enum shading_hash_case : uint32_t {
    shading_hash_case_three_words,
    shading_hash_case_four_words,
    shading_hash_case_plane,
    shading_hash_case_volume,
    shading_hash_case_four_axes
} shading_hash_case;

typedef enum shading_spectral_case : uint32_t { shading_spectral_case_indices, shading_spectral_case_colored, shading_spectral_case_neutral } shading_spectral_case;

typedef enum shading_film_case : uint32_t { shading_film_case_drawn, shading_film_case_opaque } shading_film_case;

typedef struct shading_figure_input {
    float extent;
    float band;
    shading_figure kind;
} shading_figure_input;

typedef struct shading_sample_input {
    packed_float2 point;
    metal_sampling_code sampling;
    metal_wrap_mode_code wrap;
    int32_t reach;
} shading_sample_input;

typedef struct shading_mix_input {
    packed_float4 from;
    packed_float4 to;
    float amount;
} shading_mix_input;

typedef struct shading_noise_input {
    metal_noise_source_parameters source;
    packed_float4 point;
    uint32_t field;
    float footprint;
} shading_noise_input;

typedef struct shading_segment_input {
    float extinction;
    float slope;
    float length;
    uint32_t samples;
} shading_segment_input;

typedef struct shading_slab_input {
    float asymmetry;
    float thickness;
    float cosine;
} shading_slab_input;

typedef struct shading_lens_input {
    packed_float2 point;
    float corner_radius;
    uint32_t continuous;
} shading_lens_input;

typedef struct shading_film_input {
    metal_colorant colorants[2];
    float binder;
    float thickness;
} shading_film_input;

typedef struct shading_lamp_input {
    lamp_emitter lamp;
    fluorescence body;
    packed_float3 radiance;
} shading_lamp_input;

static_assert(sizeof(shading_figure_input) == 12 && alignof(shading_figure_input) == 4);
static_assert(sizeof(shading_sample_input) == 20 && alignof(shading_sample_input) == 4);
static_assert(sizeof(shading_mix_input) == 36 && alignof(shading_mix_input) == 4);
static_assert(sizeof(shading_noise_input) == 152 && alignof(shading_noise_input) == 4);
static_assert(sizeof(shading_segment_input) == 16 && sizeof(shading_slab_input) == 12);
static_assert(sizeof(shading_lens_input) == 16 && alignof(shading_lens_input) == 4);
static_assert(sizeof(shading_film_input) == 144 && sizeof(shading_lamp_input) == 116);

#ifdef __METAL_VERSION__

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FIELDS]

[[kernel]] void primitive_probe(device packed_float2* output [[buffer(0)]],
    const device metal_field_instruction_parameters* instructions [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const Shape_sample<float> drawn = shape_composed(instructions[index], points[index].x, points[index].y, shape_empty(), shape_empty());
    output[index] = packed_float2(drawn.distance, drawn.width);
}

[[kernel]] void csg_probe(
    device packed_float2* output [[buffer(0)]], const device packed_float4* fields [[buffer(1)]], const device float* amount [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const Shape_sample<float> a{fields[index].x, fields[index].y};
    const Shape_sample<float> b{fields[index].z, fields[index].w};
    const float k = amount[index];
    const Shape_sample<float> made = [&]() -> Shape_sample<float> {
        switch (shading_csg_case(probe_case)) {
        case shading_csg_case_inverted:
            return shape_inverted(a);
        case shading_csg_case_union:
            return shape_union(a, b, k);
        case shading_csg_case_difference:
            return shape_difference(a, b, k);
        case shading_csg_case_intersection:
            return shape_intersection(a, b, k);
        case shading_csg_case_morph:
            return shape_morph(a, b, k);
        }
    }();
    output[index] = packed_float2(made.distance, made.width);
}

[[kernel]] void field_vm_probe(device packed_float3* output [[buffer(0)]],
    const device uchar* records [[buffer(1)]],
    constant metal_field_program_parameters& program [[buffer(2)]],
    const device packed_float2* points [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const Shape_sample<float> drawn = shape_sample(Shape_program{records, program}, float2(points[index]));
    output[index] = packed_float3(drawn.distance, drawn.width, shape_coverage(drawn, 0.0F, 1.0F));
}

[[kernel]] void outline_probe(
    device packed_float4* output [[buffer(0)]], constant packed_float4& rectangle [[buffer(1)]], const device packed_float2* points [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 held(rectangle);
    const float2 point(points[index]);
    const Rounded_rectangle shape{held.xy, float4(held.z), held.w};
    const Outline_place place = shape.place(point, Shape_contour::of(shape, point));
    output[index] = packed_float4(float4(place.along, place.slope, place.length));
}

[[kernel]] void figure_probe(
    device float* output [[buffer(0)]], constant shading_figure_input& figure [[buffer(1)]], const device packed_float2* points [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float2 point(points[index]);
    const float2 extent(figure.extent);
    const float band = figure.band * figure.extent;
    output[index] = [&] {
        switch (figure.kind) {
        case shading_figure_box:
            return shape_coverage(rounded_box(extent, 0.0F), point, Shape_bounds::box(extent));
        case shading_figure_disc:
            return shape_coverage(rounded_box(extent, figure.extent), point, Shape_bounds::disc(extent));
        case shading_figure_cross:
            return shape_coverage(cross_bars(extent, band, 0.0F), point, Shape_bounds::cross(extent, band));
        case shading_figure_ring:
            return shape_coverage(superellipse_ring(extent, 2.0F, band), point, Shape_bounds::ring(figure.extent, band));
        }
    }();
}

[[kernel]] void join_probe(device packed_float2* output [[buffer(0)]], const device packed_float4* discs [[buffer(1)]], constant float& reach [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const Shape_join<float> joined = fold(Steps<3U>(), Shape_join<float>{reach, 0.0F}, [&](const uint step, const Shape_join<float> held) {
        const float4 disc(discs[3U * index + step]);
        return held.joined(Shape_contour::around(disc.xy, disc.z), disc.w);
    });
    output[index] = packed_float2(joined.contour().distance, joined.mixed());
}

[[kernel]] void pulse_probe(device float* output [[buffer(0)]], constant periodic_pulse& pulse [[buffer(1)]], const device packed_float2* rows [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    output[index] = pulse_mean(pulse, rows[index].x, rows[index].y);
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

[[kernel]] void exponential_probe(device packed_float2* output [[buffer(0)]], const device float* depths [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float2(-expm1(-depths[index]), exprel(-depths[index]));
}

// --- [PROJECTIONS]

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
    output[index] = packed_float4([&]() -> float4 {
        switch (shading_projection_case(probe_case)) {
        case shading_projection_case_traced: {
            const float3 direction = ray(lens, window_of(lens), pixel).direction;
            return float4(direction, float(present(direction)));
        }
        case shading_projection_case_placed: {
            const auto onto = projected(lens, window_of(lens), projection_point(lens, pixel, 2.5F));
            return float4(onto.point, onto.depth, float(present(onto.point)));
        }
        case shading_projection_case_lit: {
            const float light = illumination(lens, pixel);
            return float4(light, float(present(light)), 0.0F, 0.0F);
        }
        }
    }());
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

// --- [COLOR]

[[kernel]] void sample_probe(device packed_float4* output [[buffer(0)]],
    const device shading_sample_input* descriptors [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const auto item = descriptors[index];
    const Texture_filter filter{item.sampling, item.reach, item.wrap, item.wrap, shading_sample_case(probe_case) == shading_sample_case_associated};
    output[index] = packed_float4(sampled(image, float2(item.point), filter));
}

[[kernel]] void association_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float4 stored = float4(inputs[index]);
    const half4 color = half4(stored);
    output[index] = packed_float4([&]() -> float4 {
        switch (shading_association_case(probe_case)) {
        case shading_association_case_unpremultiplied:
            return float4(unpremultiply(color));
        case shading_association_case_premultiplied:
            return float4(premultiply(unpremultiply(color)));
        case shading_association_case_associated:
            return associated(unpremultiply(stored));
        }
    }());
}

[[kernel]] void perceptual_probe(device packed_float4* output [[buffer(0)]], const device shading_mix_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    output[index] = packed_float4(oklch_mix(float4(item.from), float4(item.to), item.amount));
}

[[kernel]] void window_probe(device packed_float4* output [[buffer(0)]],
    const device packed_int2* places [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    constexpr uint taps = 9U;
    const int2 place(places[index / taps]);
    output[index] = packed_float4(clamped_window(image, place, clamped(image, place))[index % taps]);
}

[[kernel]] void area_probe(device packed_float4* output [[buffer(0)]],
    const device packed_float4* boxes [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const float4 box(boxes[index]);
    output[index] = packed_float4(area_average(image, box.xy, box.zw));
}

// --- [NOISE]

[[kernel]] void hash_probe(device packed_float4* output [[buffer(0)]], constant uint& side [[buffer(1)]], constant uint& seed [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const uint2 cell(index % side, index / side);
    output[index] = packed_float4(unit_draws([&]() -> uint4 {
        switch (shading_hash_case(probe_case)) {
        case shading_hash_case_three_words:
            return uint4(pcg(uint3(cell, seed)), pcg(uint3(cell, seed + 1U)).x);
        case shading_hash_case_four_words:
            return pcg(uint4(cell, seed, 1U));
        case shading_hash_case_plane:
            return hashed(int2(cell), seed);
        case shading_hash_case_volume:
            return hashed(int3(int2(cell), -7), seed);
        case shading_hash_case_four_axes:
            return hashed(int4(int2(cell), -7, 11), seed);
        }
    }()));
}

[[kernel]] void quantile_probe(device packed_float3* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float p = inputs[index];
    output[index] = packed_float3(normal_quantile(p), normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p), erfinv(2.0F * p - 1.0F));
}

[[kernel]] void unit_draws_probe(device float* output [[buffer(0)]], const device uint* words [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = unit_draws(uint2(words[index], 0U)).x;
}

[[kernel]] void sequence_probe(
    device packed_float2* output [[buffer(0)]], const device packed_uint4* inputs [[buffer(1)]], const device packed_uint2* places [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const uint4 item = uint4(inputs[index]);
    const uint4 fields = uint4(places[index].xyxy);
    output[index] = packed_float2(sample_sequence(item.xy, fields.x, fields.y, item.w)(item.z).square);
}

[[kernel]] void golden_probe(device float* output [[buffer(0)]], const device uint* indices [[buffer(1)]], uint index [[thread_position_in_grid]]) { output[index] = golden_sequence(indices[index]); }

[[kernel]] void quantized_probe(device packed_float2* output [[buffer(0)]], const device packed_float2* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    constexpr uint draws = 1U << 12U;
    const float3 code(inputs[index][0]);
    const auto light = [](const float3 stored) { return srgb_decoded(stored); };
    const float level = light(code).x;
    const float strayed =
        fold(Steps<draws>(), 0.0F, [&](const uint draw, const float held) { return held + (light(quantized(code, inputs[index][1], (float(draw) + 0.5F) / float(draws) - 0.5F, light)).x - level); });
    output[index] = packed_float2(level, strayed / float(draws));
}

[[kernel]] void noise_probe(device float* output [[buffer(0)]], const device shading_noise_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    output[index] = noise_sample<float>(item.source, float4(item.point), item.field, item.footprint);
}

// --- [MEDIA]

[[kernel]] void phase_probe(device packed_float4* output [[buffer(0)]],
    const device metal_medium_parameters* media [[buffer(1)]],
    constant uint& samples [[buffer(2)]],
    constant float& depth [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const metal_medium_parameters medium = media[index / samples];
    const auto phase = shading::phase_of(medium);
    const auto diffusion = shading::diffusion_of(shading::medium_of(medium), phase.asymmetry());
    const float cosine = metal::cospi((float(index % samples) + 0.5F) / float(samples));
    const float3 spread = shading::scattered_toward(phase, diffusion, {float3(depth), float3(0.0F), 1.0F, 1.0F}, cosine, 4U, [] { return float3(0.0F); });
    output[index] = packed_float4(phase(cosine), phase.asymmetry(), spread.x, diffusion.transport.x);
}

[[kernel]] void drawn_phase_probe(
    device float* output [[buffer(0)]], const device metal_medium_parameters* media [[buffer(1)]], constant uint& samples [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const auto phase = shading::phase_of(media[index / samples]);
    output[index] = phase.cosine(sample_sequence(uint2(0U), 0U, 0U, samples)(index % samples).square);
}

[[kernel]] void tabulated_phase_probe(
    device packed_float2* output [[buffer(0)]], const metal::texture2d<float, metal::access::read> table [[texture(0)]], constant uint& samples [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading::Tabulated_phase phase{table};
    const float draw = (float(index) + 0.5F) / float(samples);
    output[index] = packed_float2(phase(metal::cospi(draw)).x, phase.cosine(draw));
}

[[kernel]] void slab_probe(device packed_float2* output [[buffer(0)]], const device shading_slab_input* slabs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_slab_input slab = slabs[index];
    const auto diffusion = shading::diffusion_of(shading::Medium{float3(0.0F), float3(1.0F), float3(0.0F)}, slab.asymmetry);
    const auto beam = [&](const float toward, const float beyond) { return shading::slab_of(diffusion, {float3(toward / slab.cosine), float3(beyond / slab.cosine), slab.cosine, 1.0F}).beam().x; };
    output[index] = packed_float2(beam(0.0F, slab.thickness), beam(slab.thickness, 0.0F));
}

[[kernel]] void march_probe(device packed_float4* output [[buffer(0)]], const device shading_segment_input* segments [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_segment_input input = segments[index];
    const shading::Medium medium{float3(input.extinction), float3(0.0F), float3(3.0F * input.extinction)};
    const auto media = [&](const float distance, const float) { return medium * metal::fma(input.slope, distance, 1.0F); };
    const auto source = [](const auto, const auto) { return float3(0.0F); };
    const auto passed = shading::transported({{0.0F, input.length}, {0.0F, 0.0F}}, {input.samples, 0U, 1.0F, 0.0F}, float2(0.5F), media, source);
    output[index] = packed_float4(passed.transmission.x, passed.radiance.x, passed.distance().x, shading::exponential_depth(input.extinction, 0.0F, input.slope, {0.0F, input.length}));
}

[[kernel]] void local_light_probe(device float* output [[buffer(0)]],
    constant metal_local_light& light [[buffer(1)]],
    constant shading_segment_input& input [[buffer(2)]],
    constant uint& draws [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const shading::Medium medium{float3(0.0F), float3(input.extinction), float3(0.0F)};
    const auto open = [](const float3, const float3, const float) { return shading::Optical_depths{float3(0.0F), float3(0.0F), 1.0F, 1.0F}; };
    const auto source = shading::local_scattering(light, metal_phase_parameters{{0.0F, 0.0F}, {0.0F, 0.0F}, 0.0F}, 0U, float3(0.0F), float3(0.0F, 0.0F, 1.0F), open);
    const auto media = [&](const float, const float) { return medium; };
    const float2 draw(0.5F, (float(index) + 0.5F) / float(draws));
    output[index] = shading::transported({{0.0F, input.length}, {0.0F, 0.0F}}, {input.samples, 0U, 1.0F, 0.0F}, draw, media, source).radiance.x;
}

// --- [OPTICS]

[[kernel]] void lens_probe(
    device packed_float4* output [[buffer(0)]], const device shading_lens_input* inputs [[buffer(1)]], constant float& reach [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    const float2 point(item.point);
    const Rounded_lens lens{float2(60.0F, 40.0F), item.corner_radius, 20.0F, item.continuous != 0U};
    const auto height = [&](const float2 at) {
        const float distance = Rounded_rectangle{lens.half_size, float4(item.corner_radius), float(lens.continuous)}(at.x, at.y).distance;
        const float radial = metal::smoothstep(-item.corner_radius, 0.0F, distance);
        return lens.thickness * metal::sqrt(1.0F - radial * radial);
    };
    const float3 normal = convex_lens_surface(lens, lens.contour(point), 1.0F).normal;
    output[index] = packed_float4(float4(normal.xy / normal.z, central_difference(height, point, reach) / (-2.0F * reach)));
}

[[kernel]] void spectral_probe(device packed_float4* output [[buffer(0)]], const device metal_lens_glass* glasses [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const metal_lens_glass glass = glasses[index];
    const auto ramp = [](const float2 position) { return metal::saturate(0.75F + position.x * 0.05F); };
    const auto colored = [&](const float2 position) {
        const float alpha = ramp(position);
        return float4(float3(0.25F, 0.5F, 0.75F) * alpha, alpha);
    };
    const auto neutral = [&](const float2 position) { return float4(float3(ramp(position)), 1.0F); };
    const auto bent = [&](const auto picture) { return lens_light(picture, [&](const float at) { return Lens_surface{float3(0.6F, 0.0F, 0.8F), 12.0F}.crossing(at).xy; }, glass, 1.0F); };
    output[index] = packed_float4([&]() -> float4 {
        switch (shading_spectral_case(probe_case)) {
        case shading_spectral_case_indices:
            return glass.curve({fraunhofer_wavelengths.zyxx, 0.0F});
        case shading_spectral_case_colored:
            return bent(colored);
        case shading_spectral_case_neutral:
            return bent(neutral);
        }
    }());
}

[[kernel]] void two_flux_probe(device packed_float2* output [[buffer(0)]], const device packed_float3* films [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float3 film = films[index];
    output[index] = packed_float2(kubelka_munk_reflectance(film.x, film.y, film.z), kubelka_munk_transmittance(film.x, film.y));
}

[[kernel]] void color_spectrum_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* colors [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(observed(visible_light, illuminant_d65, reflecting(float4(colors[index]).xyz)).reflectance(), 1.0F);
}

[[kernel]] void pigment_mix_probe(device packed_float4* output [[buffer(0)]], const device shading_mix_input* mixes [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_mix_input held = mixes[index];
    output[index] = packed_float4(pigment_mix(float4(held.from).xyz, float4(held.to).xyz, held.amount), 1.0F);
}

[[kernel]] void rain_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* coats [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    constexpr float porosity = 0.3F;
    constexpr float water = 1.333F;
    const metal_surface_properties lacquered = with<&metal_surface_properties::coat>(dielectric_surface(float3(0.2F), 0.5F), float4(coats[index]));
    output[index] = packed_float4(wetted(lacquered, porosity, 1.0F, water).coat);
}

[[kernel]] void film_probe(device packed_float4* output [[buffer(0)]], const device shading_film_input* films [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const device shading_film_input& film = films[index];
    const float solids = film.colorants[0].share + film.colorants[1].share;
    const Pigment body = Pigment::from(film.colorants[0], film.binder, solids) + Pigment::from(film.colorants[1], film.binder, solids);
    output[index] = packed_float4([&]() -> float4 {
        switch (shading_film_case(probe_case)) {
        case shading_film_case_drawn: {
            const Pigment laid = body * film.thickness;
            return float4(laid.over(1.0F).color(), laid.hiding());
        }
        case shading_film_case_opaque:
            return float4(body.opaque().mapped([&](const float4 within) { return saunderson_external(within, film.binder); }).color(), 1.0F);
        }
    }());
}

[[kernel]] void fluorescence_probe(device packed_float4* output [[buffer(0)]], const device shading_lamp_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_lamp_input input = inputs[index];
    output[index] = packed_float4(input.lamp.fluoresced(input.body, float3(input.radiance)), 1.0F);
}

[[kernel]] void iris_probe(device float* output [[buffer(0)]],
    const device metal_iris_parameters* irises [[buffer(1)]],
    const device float* radii [[buffer(2)]],
    const device packed_float4* boxes [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    metal_table_texture rule [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    output[index] = iris_mass(irises[index / count], radii[index / count], 0.0F, float4(boxes[index % count]), rule);
}

[[kernel]] void iris_point_probe(
    device packed_float2* output [[buffer(0)]], const device metal_iris_parameters* irises [[buffer(1)]], constant uint& side [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const uint cell = index % (side * side);
    output[index] = packed_float2(iris_point(irises[index / (side * side)], (float2(cell % side, cell / side) + 0.5F) / float(side)));
}
#endif
