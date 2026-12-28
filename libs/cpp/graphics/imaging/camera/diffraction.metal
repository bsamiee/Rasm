#include <metal_stdlib>

#include "aperture.h"
#include "diffraction.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "lens.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Aperture_edge {
    float2 segment;
    float2 middle;
};

struct Diffraction_aperture {
    Iris_boundary boundary;
    float horizontal_scale;
    uint blades;
    uint count;
    uint symmetry_order;

    [[gnu::always_inline]] static auto of(const imaging_diffraction star, const float2 extent) -> Diffraction_aperture {
        const Iris_boundary boundary = iris_radius(star.iris);
        const float horizontal_scale = 1.0F / star.iris.squeeze;
        const uint blades = metal::min(uint(metal::max(star.iris.blades, 3)), uint(iris_most_blades));
        const auto curved_segments_per_blade = [&] {
            const float2 corner = 0.5F * float2(horizontal_scale, 1.0F) * extent;
            const float phase = airy_zero * star.iris.circumradius * metal::length(corner) / imaging_diffraction_narrowest(star);
            return uint(metal::clamp(metal::ceil(M_PI_F * metal::sqrt(phase) / float(blades)), 1.0F, float(uint(iris_most_blades) / blades)));
        };
        const uint count = boundary.sector == 0.0F ? 0U : blades * (star.iris.roundness != 0.0F ? curved_segments_per_blade() : 1U);
        return {boundary, horizontal_scale, blades, count, 1U + uint(blades % 2U == 0U && boundary.nearby == 0)};
    }

    auto edge(const uint index) const -> Aperture_edge {
        const auto corner = [&](const uint at) {
            const auto uneven = [&] {
                const uint parts = count / blades;
                const int blade = int(at / parts);
                const float angle = metal::mix(boundary.corner(blade), boundary.corner(blade + 1), float(at % parts) / float(parts));
                return boundary.reach(angle, blade) * bearing(angle);
            };
            const auto even = [&] {
                const float angle = boundary.phase + math_tau * float(at) / float(count);
                return boundary(angle) * bearing(angle);
            };
            return (boundary.nearby > 0 ? uneven() : even()) * float2(horizontal_scale, 1.0F);
        };
        const float2 from = corner(index);
        const float2 to = corner(index + 1U);
        return {to - from, 0.5F * (to + from)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Power>
[[gnu::always_inline]] inline auto diffracted_energy(const imaging_diffraction star, const float2 offset, const Power power) -> float3 {
    const Steps<uint(imaging_diffraction_sample_limit)> rounds(metal::max(star.samples, 1U));
    const uint wavelengths = metal::clamp(4U * rounds.count, uint(metal_spectral_visible_wavelengths), uint(metal_spectral_most_wavelengths));
    const Sample_sequence places = sample_sequence(uint2(0U), 0U, 0U, metal::max(4U * rounds.count, wavelengths));
    const auto landed = [&](const uint4 index, const float4 length) {
        const auto subpixel_position = [&](const int lane) { return offset + places(index[lane]).square - 0.5F; };
        return power(airy_zero / (star.radius * metal::mix(float4(1.0F), length / airy_wavelength, star.dispersion)),
            metal::transpose(metal::float4x2(subpixel_position(0), subpixel_position(1), subpixel_position(2), subpixel_position(3))));
    };
    const auto banded = [&](const float middle) {
        return fold(rounds, 0.0F, [&](const uint round, const float held) {
            const uint4 index = 4U * round + uint4(0U, 1U, 2U, 3U);
            const float4 spread = lanes_of<4, float>([&](const int lane) { return places(index[lane], 1U).square.x; });
            return held + metal::dot(landed(index, middle * (1.0F + star.bandwidth * (spread - 0.5F))), float4(0.25F));
        }) / float(rounds.count);
    };
    const auto daylight = [&] {
        const metal_spectral_quadrature range = with<&metal_spectral_quadrature::count>(metal_spectral_quadrature(visible_light), wavelengths);
        const auto light = [&](const Wavelengths at) { return landed(uint4(metal::max((at.length - range.shortest) / at.spacing, 0.0F)), at.length); };
        return observed(range, illuminant_d65, light).reflectance(star.gamut);
    };
    const float3 bands(star.bands);
    return bands.x > 0.0F ? float3(banded(bands.x), banded(bands.y), banded(bands.z)) : star.dispersion == 0.0F ? float3(banded(airy_wavelength)) : daylight();
}

[[gnu::always_inline]] inline auto star_of_blades(const imaging_diffraction star, const float2 offset, const Diffraction_aperture pupil, const threadgroup Aperture_edge* edges) -> float3 {
    const auto amplitude = [&](const float4 across, const float4 down) {
        const auto disk = [&] {
            const float4 x = across * pupil.horizontal_scale;
            const float4 radius = pupil.boundary.scale * metal::sqrt(x * x + down * down);
            const auto jinc = [](const float r) { return safe_div(2.0F * bessel<1U>(r), r, 1.0F); };
            const float area = M_PI_F * pupil.boundary.scale * pupil.boundary.scale * pupil.horizontal_scale;
            return Phasor(area * float4(jinc(radius.x), jinc(radius.y), jinc(radius.z), jinc(radius.w)));
        };
        const auto contour = [&](const Aperture_edge edge) {
            const float4 half_phase_span = 0.5F * (across * edge.segment.x + down * edge.segment.y);
            const float4 sinc = safe_div(metal::sin(half_phase_span), half_phase_span, float4(1.0F));
            const float4 phase = -(across * edge.middle.x + down * edge.middle.y);
            return metal::float2x4(phase, sinc * (across * edge.segment.y - down * edge.segment.x));
        };
        const auto symmetric_contour = [&] {
            const float4 sum = fold(Steps<uint(iris_most_blades) / 2U>(pupil.count / 2U), float4(0.0F), [&](const uint index, const float4 held) {
                const auto edge = contour(edges[index]);
                return metal::fma(edge[1], metal::sin(edge[0]), held);
            });
            return Phasor(float4(0.0F), 2.0F * sum);
        };
        const auto asymmetric_contour = [&] {
            return fold(Steps<uint(iris_most_blades)>(pupil.count), Phasor(), [&](const uint index, const Phasor held) {
                const auto edge = contour(edges[index]);
                return held + Phasor::turned(edge[0] / math_tau) * edge[1];
            });
        };
        return pupil.count == 0U ? disk() : (pupil.symmetry_order == 2U ? symmetric_contour() : asymmetric_contour()) * safe_div(float4(1.0F), across * across + down * down);
    };
    const float obstruction = metal::saturate(star.iris.obstruction);
    const auto vaned = [&](const float4 across, const float4 down) {
        return fold(Steps<uint(lens_vane_limit)>(star.glass.vanes), Phasor(), [&](const uint index, const Phasor held) {
            const float angle = math_tau * float(index) / float(star.glass.vanes) - star.glass.vane_turn;
            const float2 axis = bearing(angle);
            const float rim = pupil.boundary(angle);
            const float half_length = 0.5F * (1.0F - obstruction) * rim;
            const float4 along = axis.x * across + axis.y * down;
            const float4 beside = axis.x * down - axis.y * across;
            const float4 blocked = 4.0F * half_length * star.glass.vane_width * sinc(M_1_PI_F * half_length * along) * sinc(M_1_PI_F * star.glass.vane_width * beside);
            return held + Phasor::turned(along * (-0.5F * (1.0F + obstruction) * rim / math_tau)) * blocked;
        });
    };
    const float area = iris_area(star.iris) - pupil.horizontal_scale * vaned(float4(0.0F), float4(0.0F)).real.x;
    const bool center = metal::all(offset == 0.0F);
    const auto airy_pixel_energy = [&](const float frequency) {
        const float2 sides = 0.5F * frequency * pupil.boundary.scale * float2(pupil.horizontal_scale, 1.0F);
        const float2 angles = metal::precise::atan2(sides.yx, sides);
        const auto sector = [](const float width, const float angle) {
            const float2 rays = 0.5F * angle * (1.0F + metal::rsqrt(3.0F) * float2(-1.0F, 1.0F));
            const auto energy = [](const float r) { return metal::saturate(1.0F - metal::length_squared(float2(bessel<0U>(r), bessel<1U>(r)))); };
            return M_1_PI_F * angle * (energy(width / metal::cos(rays.x)) + energy(width / metal::cos(rays.y)));
        };
        return sector(sides.x, angles.x) + sector(sides.y, angles.y);
    };
    const auto wave_power = [&](const float4 frequency, const metal::float2x4 axes) {
        const float4 across = frequency * axes[0];
        const float4 down = frequency * axes[1];
        const Phasor whole = amplitude(across, down);
        const Phasor ring = obstruction > 0.0F ? whole - amplitude(obstruction * across, obstruction * down) * (obstruction * obstruction) : whole;
        const Phasor open = star.glass.vanes > 0U ? ring - vaned(pupil.horizontal_scale * across, down) * pupil.horizontal_scale : ring;
        const float4 energy = metal::select(open.power(), float4(area * area), across * across + down * down < metal::sqrt(FLT_EPSILON));
        return energy * frequency * frequency / (math_tau * math_tau * area);
    };
    const bool whole_pixel = center && pupil.count == 0U && obstruction == 0.0F && star.glass.vanes == 0U && airy_zero / star.radius * pupil.boundary.scale > 1.0F;
    const auto power = [&](const float4 frequency, const metal::float2x4 axes) {
        return whole_pixel ? float4(airy_pixel_energy(frequency.x), airy_pixel_energy(frequency.y), airy_pixel_energy(frequency.z), airy_pixel_energy(frequency.w)) : wave_power(frequency, axes);
    };
    return area > 0.0F ? diffracted_energy(star, offset, power) : float3(0.0F);
}

[[gnu::always_inline]] inline auto star_of_waves(const imaging_diffraction star, const float2 offset, const metal::texture2d<float, metal::access::sample> waves, const uint2 extent) -> float3 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const float narrowest = airy_zero / imaging_diffraction_narrowest(star);
    const float side = 2.0F * star.iris.circumradius / math_tau;
    const float2 middle = float2(extent / 2U) + 0.5F;
    const auto power = [&](const float4 frequency, const metal::float2x4 axes) {
        const float4 closer = frequency / narrowest;
        const auto seen = [&](const int lane) {
            const float3 wave = waves.sample(linear, (middle + closer[lane] * float2(axes[0][lane], axes[1][lane])) / float2(extent)).xyz;
            return safe_div(metal::length_squared(wave.xy), wave.z);
        };
        return float4(seen(0), seen(1), seen(2), seen(3)) * frequency * frequency * (side * side / star.iris.squeeze);
    };
    return diffracted_energy(star, offset, power);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_diffraction_pupil(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_diffraction& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal_iris_parameters iris = with<&metal_iris_parameters::squeeze>(metal_iris_parameters(record.iris), 1.0F);
    const float side = float(output.get_width());
    const float width = 2.0F * iris.circumradius / side;
    const float2 offset = shading::sample_position(position) - 0.5F * side;
    const float2 outline = iris_outline(iris)(offset);
    const float light = opening_light(picture, record.glass, iris.circumradius, offset * width, outline.x * width, width).a;
    const float open = iris_weights(iris, 0.0F)(outline, 1.0F / width, 1.0F).a;
    const float wave = open * metal::sqrt(metal::max(light, 0.0F));
    output.write(float4(wave, 0.0F, wave * wave, 0.0F), position);
}

[[kernel]] void imaging_diffraction_transform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> waves [[texture(1)]],
    constant imaging_diffraction& record [[buffer(0)]],
    constant imaging_diffraction_axis& axis [[buffer(1)]]) {
    const uint2 at = grid_position();
    const uint count = waves.get_width();
    const float texel = 2.0F * record.iris.circumradius / (axis.squeeze * float(count));
    const float turns = airy_zero / (math_tau * imaging_diffraction_narrowest(record)) * texel * axis.spacing * (float(at.x) - axis.middle);
    const float3 sum = fold(Steps<uint(imaging_diffraction_pupil_limit)>(count), float3(0.0F), [&](const uint index, const float3 held) {
        const float4 wave = waves.read(uint2(index, at.y));
        const float turn = turns * (float(index) + 0.5F - 0.5F * float(count));
        return held + float3(complex_product(bearing(-math_tau * (turn - metal::rint(turn))), wave.xy), wave.z);
    });
    output.write(float4(sum / float(count), 0.0F), at.yx);
}

[[kernel]] void imaging_diffraction_star(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> waves [[texture(1)]],
    constant imaging_diffraction& record [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 lanes [[threads_per_threadgroup]]) {
    threadgroup Aperture_edge edges[iris_most_blades];
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const imaging_diffraction star = record;
    const Diffraction_aperture opening = Diffraction_aperture::of(star, float2(extent));
    each_share<iris_most_blades>(opening.count / opening.symmetry_order, {lane, lanes.x * lanes.y}, [&](const uint index) { edges[index] = opening.edge(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float2 offset = float2(int2(position) - int2(extent / 2U));
    const float3 light = metal::is_null_texture(waves) ? star_of_blades(star, offset, opening, edges) : star_of_waves(star, offset, waves, extent);
    output.write(float4(light, float(metal::all(offset == 0.0F))), position);
}
