#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"

#include "probes.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint probe_case [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Limb_picture {
    uint side;
    float width MEANING("Texels from one side of the limb to the other");

    auto get_width(const uint level = 0U) const -> uint { return side >> level; }

    auto get_height(const uint level = 0U) const -> uint { return side >> level; }

    auto get_num_mip_levels() const -> uint { return metal::ctz(side) + 1U; }

    auto read(const uint2 at, const uint level = 0U) const -> float4 {
        const float texel = float(1U << level);
        const float from = float(at.x) * texel - 0.5F * float(side);
        const float to = from + texel;
        return float4(0.5F * (to * metal::abs(to) - from * metal::abs(from)) / texel - 0.5F * width);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto projected(const shading_camera_lens lens, const float3 view) -> float4 {
    const float2 onto = image_point(lens, view);
    return float4(onto, view_depth(lens, view), float(present(onto)));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CAMERAS]

[[kernel]] void distortion_probe(device metal::float4x4* output [[buffer(0)]],
    const device shading_camera_distortion* lenses [[buffer(1)]],
    const device packed_float2* points [[buffer(2)]],
    uint index [[thread_position_in_grid]]) {
    const auto lens = lenses[index];
    const packed_float2 point = points[index];
    const auto warped = shading_camera_distorted(lens, point);
    const auto restored = shading_camera_undistorted(lens, point);
    const auto observed = [](const packed_float2 result) {
        const float2 mapped(result);
        return float4(mapped, float(present(mapped)), 0.0F);
    };
    output[index] = metal::float4x4(observed(warped), observed(restored), observed(shading_camera_undistorted(lens, warped)), observed(shading_camera_distorted(lens, restored)));
}

[[kernel]] void projection_probe(
    device metal::float2x4* output [[buffer(0)]], const device shading_camera_lens* lenses [[buffer(1)]], const device packed_float2* points [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const auto lens = lenses[index];
    const float2 pixel = float2(points[index]);
    const float3 heading = direction(lens, pixel);
    output[index] = metal::float2x4(float4(heading, float(present(heading))), projected(lens, view_point(lens, pixel, 2.5F)));
}

[[kernel]] void projected_probe(
    device packed_float4* output [[buffer(0)]], const device packed_float4* views [[buffer(1)]], constant shading_camera_lens& lens [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(projected(lens, float4(views[index]).xyz));
}

[[kernel]] void rotate_probe(
    device packed_float4* output [[buffer(0)]], const device packed_float4* points [[buffer(1)]], constant packed_quaternion& turn [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(rotated(float4(turn), float4(points[index]).xyz), 0.0F);
}

// --- [COLOR]

[[kernel]] void association_probe(device metal::float3x4* output [[buffer(0)]], const device packed_float4* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float4 stored = float4(inputs[index]);
    const half4 straight = unpremultiply(half4(stored));
    output[index] = metal::float3x4(float4(straight), float4(premultiply(straight)), associated(unpremultiply(stored)));
}

[[kernel]] void two_flux_probe(device packed_float2* output [[buffer(0)]], const device packed_float3* films [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float3 film = films[index];
    output[index] = packed_float2(kubelka_munk_reflectance(film.x, film.y, film.z), kubelka_munk_transmittance(film.x, film.y));
}

[[kernel]] void pigment_mix_probe(device packed_float4* output [[buffer(0)]], const device shading_mix_input* mixes [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_mix_input held = mixes[index];
    output[index] = packed_float4(pigment_mix(float4(held.from).xyz, float4(held.to).xyz, held.amount), 1.0F);
}

[[kernel]] void perceptual_probe(device packed_float4* output [[buffer(0)]], const device shading_mix_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const auto item = inputs[index];
    output[index] = packed_float4(oklch_mix(float4(item.from), float4(item.to), item.amount));
}

[[kernel]] void quantized_probe(device packed_float2* output [[buffer(0)]], const device packed_float2* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    constexpr uint draws = 1U << 12U;
    const float3 code(inputs[index][0]);
    const auto light = [](const float3 stored) { return srgb_decoded(stored); };
    const float level = light(code).x;
    const float strayed =
        fold(Steps<draws>(), 0.0F, [&](const uint draw, const float held) { return held + (light(quantized(code, inputs[index][1], (float(draw) + 0.5F) / float(draws) - 0.5F, light)).x - level); });
    output[index] = packed_float2(level, strayed / float(draws));
}

[[kernel]] void spectral_probe(device metal::float3x4* output [[buffer(0)]], const device shading_optical_index* curves [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float3 lines(shading_fraunhofer_wavelengths);
    const shading_optical_index curve = curves[index];
    const float middle = curve({float4(lines.y), 0.0F}).x;
    const auto ramp = [&](const float length) { return metal::saturate(0.75F + 5.0F * (middle - curve({float4(length), 0.0F}).x)); };
    const auto colored = dispersed(shading_spectrum_samples_visible.count, [&](const float length) { return float4(0.25F, 0.5F, 0.75F, 1.0F) * ramp(length); });
    const auto neutral = dispersed(shading_spectrum_samples_visible.count, [&](const float length) { return float4(float3(ramp(length)), 1.0F); });
    output[index] = metal::float3x4(curve({lines.zyxx, 0.0F}), colored, neutral);
}

[[kernel]] void color_spectrum_probe(device packed_float4* output [[buffer(0)]], const device packed_float4* colors [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float4(observed(shading_spectrum_samples_visible, shading_spectrum_daylight_d65, Band_spectrum::reflecting(float4(colors[index]).xyz)).reflectance(), 1.0F);
}

[[kernel]] void shown_probe(device packed_float4* output [[buffer(0)]], const device shading_shown_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_shown_input input = inputs[index];
    const Band_spectrum body = Band_spectrum::loaded(input.bands);
    const float3 color = body.color();
    output[index] = packed_float4(input.light(color, mean_level(color) * body.metamerism()), 1.0F);
}

[[kernel]] void fluorescence_probe(device packed_float4* output [[buffer(0)]], const device shading_lamp_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_lamp_input input = inputs[index];
    output[index] = packed_float4(input.lamp.fluoresced(input.body, float3(input.radiance)), 1.0F);
}

// --- [FIELDS]

[[kernel]] void primitive_probe(
    device packed_float2* output [[buffer(0)]], const device field_instruction* instructions [[buffer(1)]], const device packed_float2* points [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const Shape_sample<float> drawn = shape_composed(instructions[index], points[index].x, points[index].y, {}, {});
    output[index] = packed_float2(drawn.distance, drawn.width);
}

[[kernel]] void csg_probe(
    device packed_float2* output [[buffer(0)]], const device packed_float4* fields [[buffer(1)]], const device float* amount [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 field(fields[index]);
    const float2 other = probe_case == shading_distance_field_inverted ? field.xy : field.zw;
    const field_instruction step{.operation = shading_distance_field(probe_case), .first = packed_float4(amount[index], 0.0F, 0.0F, 0.0F)};
    const Shape_sample<float> made = shape_composed(step, 0.0F, 0.0F, {other.x, other.y}, {field.x, field.y});
    output[index] = packed_float2(made.distance, made.width);
}

[[kernel]] void field_vm_probe(device packed_float3* output [[buffer(0)]],
    const device packed_float2* points [[buffer(1)]],
    const device uchar* records [[buffer(2)]],
    constant field_program& program [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const Shape_sample<float> drawn = Shape_program{records, program}(points[index].x, points[index].y);
    output[index] = packed_float3(drawn.distance, drawn.width, shape_coverage(drawn, 0.0F, 1.0F));
}

[[kernel]] void traced_probe(device packed_float2* output [[buffer(0)]],
    const device packed_float2* rows [[buffer(1)]],
    const device field_instruction* steps [[buffer(2)]],
    constant float& width [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const Limb_picture limb{256U, width};
    const float2 row = float2(rows[index]) / float(limb.side);
    const Dual<2> x(row.x, float2(row.y, 0.0F));
    const Dual<2> y(0.0F, float2(0.0F, row.y));
    const auto pictures = [&](const field_instruction step, const Dual<2>& across, const Dual<2>& up) { return picture_distance(limb, step, across, up); };
    const auto drawn = [&](const uint first, const uint last) {
        const auto held = fold(Steps<3U>(last - first), Shape_stack<Dual<2>, metal::make_integer_sequence<ushort, 2>>{}, [&](const uint step, const auto stack) {
            return stack.after(steps[first + step], x, y, pictures);
        });
        return Shape_contour::of(held.samples[0]).area();
    };
    output[index] = packed_float2(drawn(1U, 2U), drawn(0U, 3U));
}

[[kernel]] void outline_probe(
    device packed_float4* output [[buffer(0)]], const device packed_float2* points [[buffer(1)]], constant packed_float4& rectangle [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 held(rectangle);
    const float2 point(points[index]);
    const Rounded_rectangle shape{held.xy, float4(held.z), held.w};
    const Outline_place place = shape.place(point, Shape_contour::of(shape, point));
    output[index] = packed_float4(float4(place.along, place.slope, place.length));
}

[[kernel]] void figure_probe(
    device float* output [[buffer(0)]], const device packed_float2* points [[buffer(1)]], constant shading_figure_input& figure [[buffer(2)]], uint index [[thread_position_in_grid]]) {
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
            return shape_coverage(superellipse(extent, 2.0F, 1.0F - figure.band), point, Shape_bounds::disc(extent, 1.0F - figure.band));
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

[[kernel]] void noise_probe(device float* output [[buffer(0)]], const device shading_noise_input* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    shading_noise_input item = inputs[index];
    item.noise.basis = is_function_constant_defined(probe_case) ? shading_noise_basis(probe_case) : item.noise.basis;
    const float4 point(item.point);
    const Surface_location place{point.xyz, float3(item.footprint, 0.0F, 0.0F), float3(0.0F, item.footprint, 0.0F)};
    output[index] = item.noise.share(Field_site(place, point.w)).value;
}

// --- [MEDIA]

[[kernel]] void phase_probe(device packed_float4* output [[buffer(0)]],
    const device shading_medium_settings* media [[buffer(1)]],
    constant float& depth [[buffer(2)]],
    uint2 grid [[threads_per_grid]],
    uint2 at [[thread_position_in_grid]]) {
    const shading_medium_settings medium = media[at.y];
    const auto phase = graphics::shading::phase_of(medium);
    const auto diffusion = graphics::shading::diffusion_of(graphics::shading::medium_of(medium), phase.asymmetry());
    const float cosine = metal::cospi((float(at.x) + 0.5F) / float(grid.x));
    const float3 spread = graphics::shading::scattered_toward(phase, diffusion, {float3(depth), float3(0.0F), 1.0F, 1.0F}, cosine, 4U, [] { return float3(0.0F); });
    output[at.y * grid.x + at.x] = packed_float4(phase(cosine), phase.asymmetry(), spread.x, diffusion.transport.x);
}

[[kernel]] void tabulated_phase_probe(
    device packed_float2* output [[buffer(0)]], const metal::texture2d<float, metal::access::read> table [[texture(0)]], uint samples [[threads_per_grid]], uint index [[thread_position_in_grid]]) {
    const graphics::shading::Tabulated_phase phase{table};
    const float draw = (float(index) + 0.5F) / float(samples);
    output[index] = packed_float2(phase(metal::cospi(draw)).x, phase.cosine(draw));
}

[[kernel]] void slab_probe(device packed_float2* output [[buffer(0)]], const device shading_slab_input* slabs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_slab_input slab = slabs[index];
    const auto diffusion = graphics::shading::diffusion_of(graphics::shading::Medium{float3(0.0F), float3(1.0F), float3(0.0F)}, slab.asymmetry);
    const auto beam = [&](const float toward, const float beyond) {
        return graphics::shading::slab_of(diffusion, {float3(toward / slab.cosine), float3(beyond / slab.cosine), slab.cosine, 1.0F}).beam().x;
    };
    output[index] = packed_float2(beam(0.0F, slab.thickness), beam(slab.thickness, 0.0F));
}

[[kernel]] void march_probe(device packed_float3* output [[buffer(0)]], const device shading_segment_input* segments [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const shading_segment_input input = segments[index];
    const graphics::shading::Medium medium{float3(input.extinction), float3(0.0F), float3(3.0F * input.extinction)};
    const auto media = [&](const float distance, const float) { return medium * metal::fma(input.slope, distance, 1.0F); };
    const auto source = [](const auto, const auto) { return float3(0.0F); };
    const auto passed = graphics::shading::transported({{0.0F, input.length}, {0.0F, 0.0F}}, {input.samples, 0U, 1.0F, 0.0F}, float2(0.5F), media, source);
    output[index] = packed_float3(passed.transmission.x, passed.radiance.x, passed.distance().x);
}

[[kernel]] void lamp_scattering_probe(device float* output [[buffer(0)]],
    constant shading_light& light [[buffer(1)]],
    constant shading_segment_input& input [[buffer(2)]],
    uint draws [[threads_per_grid]],
    uint index [[thread_position_in_grid]]) {
    const graphics::shading::Medium medium{float3(0.0F), float3(input.extinction), float3(0.0F)};
    const auto open = [](const float3, const float3, const float) { return graphics::shading::Optical_depths{float3(0.0F), float3(0.0F), 1.0F, 1.0F}; };
    const Ray sight{float3(0.0F), float3(0.0F, 0.0F, 1.0F)};
    const auto source =
        graphics::shading::in_scattering(graphics::shading::Light{light}, shading_medium_phase{{0.0F, 0.0F}, {0.0F, 0.0F}, 0.0F}, 0U, sight, fibonacci_point(index, draws).square, open);
    const auto media = [&](const float, const float) { return medium; };
    const float2 draw(0.5F, (float(index) + 0.5F) / float(draws));
    output[index] = graphics::shading::transported({{0.0F, input.length}, {0.0F, 0.0F}}, {input.samples, 0U, 1.0F, 0.0F}, draw, media, source).radiance.x;
}

// --- [NUMERICS]

[[kernel]] void exponential_probe(device packed_float2* output [[buffer(0)]], const device float* depths [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = packed_float2(-expm1(-depths[index]), exprel(-depths[index]));
}

[[kernel]] void quantile_probe(device packed_float3* output [[buffer(0)]], const device float* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const float p = inputs[index];
    output[index] = packed_float3(normal_quantile(p), normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p), erfinv(2.0F * p - 1.0F));
}

// --- [RANDOM]

[[kernel]] void hash_probe(device packed_float4* output [[buffer(0)]], constant uint& seed [[buffer(1)]], uint2 grid [[threads_per_grid]], uint2 cell [[thread_position_in_grid]]) {
    output[cell.y * grid.x + cell.x] = packed_float4(unit_draws([&]() -> uint4 {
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

[[kernel]] void unit_draws_probe(device float* output [[buffer(0)]], const device uint* words [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = unit_draws(uint2(words[index], 0U)).x;
}

[[kernel]] void sequence_probe(device packed_float2* output [[buffer(0)]], constant packed_uint3& block [[buffer(1)]], uint3 grid [[threads_per_grid]], uint3 at [[thread_position_in_grid]]) {
    const auto sequence = sample_sequence(grid.yz * block.x + at.yz, block.y, block.z, grid.x);
    output[(at.z * grid.y + at.y) * grid.x + at.x] = packed_float2(sequence(at.x).square);
}

// --- [TEXTURES]

[[kernel]] void sample_probe(device packed_float4* output [[buffer(0)]],
    const device shading_sample_input* descriptors [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const auto item = descriptors[index];
    const Texture_filter filter{item.sampling, item.reach, item.wrap, item.wrap, shading_sample_case(probe_case) == shading_sample_case_associated};
    output[index] = packed_float4(sampled(image, float2(item.point), filter));
}

[[kernel]] void neighbor_probe(device metal::array<float4, 9>* output [[buffer(0)]],
    const device packed_int2* places [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const int2 place(places[index]);
    output[index] = clamped_window(image, place, clamped(image, place));
}

[[kernel]] void area_probe(device packed_float4* output [[buffer(0)]],
    const device packed_float4* boxes [[buffer(1)]],
    metal::texture2d<float, metal::access::read> image [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const float4 box(boxes[index]);
    output[index] = packed_float4(area_average(image, box.xy, box.zw));
}
