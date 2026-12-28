#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/dispatch.hpp"

extern "C" {
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto over_sphere = [](std::size_t samples, auto value) static {
    const auto ring = [&](std::size_t at) { return value(at) * std::sin(std::numbers::pi * (static_cast<double>(at) + 0.5) / static_cast<double>(samples)); };
    const auto rings = std::views::indices(samples) | std::views::transform(ring);
    return std::ranges::fold_left(rings, 0.0, std::plus{}) * 2 * std::numbers::pi * std::numbers::pi / static_cast<double>(samples);
};

auto droplets(float diameter) -> metal_medium_parameters {
    return {
        .code = metal_medium_code_droplets, .phase = {}, .emission = {}, .droplets = {.diameter = diameter, .content = 3e-4F, .liquid_density = 1000, .liquid_ior = 1.333F, .liquid_absorption = {}}
    };
}

auto lobes(metal_phase_lobe first, metal_phase_lobe second, float share, float albedo) -> metal_medium_parameters {
    const packed_float3 scattered{.x = albedo, .y = albedo, .z = albedo};
    return {.code = metal_medium_code_free_path, .phase = {.first = first, .second = second, .share = share}, .emission = {}, .free_path = {.length = {.x = 1, .y = 1, .z = 1}, .albedo = scattered}};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Phase functions integrate to one and spreading octaves keep the energy a buried beam still carries", "[gpu][shading][medium]") {
    constexpr std::uint32_t samples = 32'768;
    constexpr float depth = 3;
    const std::vector media{
        lobes({.asymmetry = 0, .alpha = 1}, {}, 0, 1),
        lobes({.asymmetry = 0.85F, .alpha = 0}, {.asymmetry = -0.3F, .alpha = 0}, 0.2F, 0.9F),
        lobes({.asymmetry = 0.6F, .alpha = 20}, {.asymmetry = 0.97F, .alpha = 0}, 0.5F, 1),
        droplets(5e-8F),
        droplets(5e-7F),
        droplets(3e-6F),
        droplets(1.2e-5F),
        droplets(4e-5F)
    };
    const auto result = probe<std::array<float, 4>>("phase_probe", media.size() * samples, media, std::array{samples}, std::array{depth});
    std::ranges::for_each(std::views::indices(media.size()), [&](std::size_t medium) {
        CAPTURE(medium);
        const auto row = std::span{result}.subspan(medium * samples, samples);
        const auto mean = [&](std::size_t at) { return double(row[at][0]) * std::cos(std::numbers::pi * (static_cast<double>(at) + 0.5) / samples); };
        CHECK_THAT(over_sphere(samples, [&](std::size_t at) { return double(row[at][0]); }), WithinAbs(1.0, 2e-3));
        CHECK_THAT(over_sphere(samples, mean), WithinAbs(double(row[0][1]), 2e-3));
        CHECK_THAT(over_sphere(samples, [&](std::size_t at) { return double(row[at][2]); }), WithinRel(std::exp(-double(depth) * double(row[0][3])), 3e-3));
    });
}

TEST_CASE_METHOD(shading::Probes, "Directions drawn from a phase function have the first two moments of its lobes", "[gpu][shading][medium]") {
    constexpr std::uint32_t samples = 65'536;
    constexpr float depth = 1;
    const std::vector media{
        lobes({.asymmetry = 0, .alpha = 1}, {}, 0, 1),
        lobes({.asymmetry = 0.85F, .alpha = 0}, {.asymmetry = -0.3F, .alpha = 0}, 0.2F, 1),
        lobes({.asymmetry = 0.6F, .alpha = 20}, {.asymmetry = 0.4F, .alpha = 250}, 0.5F, 1),
        droplets(3e-6F)
    };
    const auto drawn = probe<float>("drawn_phase_probe", media.size() * samples, media, std::array{samples});
    const auto value = probe<std::array<float, 4>>("phase_probe", media.size() * samples, media, std::array{samples}, std::array{depth});
    std::ranges::for_each(std::views::indices(media.size()), [&](std::size_t medium) {
        CAPTURE(medium);
        const auto moment = [&](double power) {
            const auto exact = [&](std::size_t at) { return double(value[(medium * samples) + at][0]) * std::pow(std::cos(std::numbers::pi * (static_cast<double>(at) + 0.5) / samples), power); };
            const auto found =
                std::ranges::fold_left(std::span{drawn}.subspan(medium * samples, samples), 0.0, [&](double held, float cosine) { return held + (std::pow(double(cosine), power) / samples); });
            CHECK_THAT(found, WithinAbs(over_sphere(samples, exact), 3e-3));
        };
        moment(1);
        moment(2);
    });
}

TEST_CASE_METHOD(shading::Probes, "A tabulated phase function interpolates its table and draws cosines from its distribution", "[gpu][shading][medium]") {
    constexpr NSUInteger width = 512;
    constexpr std::uint32_t samples = 4096;
    constexpr double asymmetry = 0.7;
    const auto phase = [](double cosine) static { return (1 - (asymmetry * asymmetry)) / (4 * std::numbers::pi * std::pow(1 + (asymmetry * asymmetry) - (2 * asymmetry * cosine), 1.5)); };
    const auto cumulative = [](double cosine) static { return ((1 + asymmetry) / (2 * asymmetry)) * (1 - ((1 - asymmetry) / std::sqrt(1 + (asymmetry * asymmetry) - (2 * asymmetry * cosine)))); };
    const auto texels = std::views::indices(2 * width) | std::views::transform([&](NSUInteger at) {
        const double cosine = std::cos(std::numbers::pi * static_cast<double>(at % width) / (width - 1));
        const auto level = static_cast<float>(at < width ? phase(cosine) : asymmetry);
        return std::array{level, level, level, static_cast<float>(cumulative(cosine))};
    }) | std::ranges::to<std::vector>();
    const auto result = texture_probe<std::array<float, 2>>("tabulated_phase_probe", samples, MTLSizeMake(width, 2, 1), texels, std::array{samples});
    std::ranges::for_each(std::views::indices(result.size()), [&](std::size_t at) {
        CAPTURE(at);
        const double draw = (static_cast<double>(at) + 0.5) / samples;
        CHECK_THAT(double(result[at][0]), WithinRel(phase(std::cos(std::numbers::pi * draw)), 2e-3));
        CHECK_THAT(cumulative(double(result[at][1])), WithinAbs(draw, 2e-3));
    });
}

TEST_CASE_METHOD(shading::Probes, "Light entering a slab that absorbs nothing leaves through its two faces", "[gpu][shading][medium]") {
    const auto slabs = shading::crossed([](float asymmetry, float thickness, float cosine) static { return shading_slab_input{.asymmetry = asymmetry, .thickness = thickness, .cosine = cosine}; },
        std::array{0.0F, 0.85F},
        std::array{0.5F, 4.0F, 60.0F},
        std::array{0.2F, 0.6F, 1.0F});
    const auto result = probe<std::array<float, 2>>("slab_probe", slabs.size(), slabs);
    std::ranges::for_each(std::views::zip(slabs, result), [](const auto& entry) static {
        const auto& [slab, faces] = entry;
        CAPTURE(slab.asymmetry, slab.thickness, slab.cosine);
        const double unscattered = double(slab.cosine) * std::exp(-(1 - double(slab.asymmetry)) * double(slab.thickness) / double(slab.cosine));
        CHECK_THAT(((double(faces[0]) + double(faces[1])) / 2) + unscattered, WithinRel(double(slab.cosine), 5e-3));
    });
}

TEST_CASE_METHOD(shading::Probes, "Marched transmittance, emission and mean depth match their closed forms at any sample count", "[gpu][shading][medium]") {
    const auto segments = shading::crossed(
        [](float extinction, float slope, std::uint32_t samples) static { return shading_segment_input{.extinction = extinction, .slope = slope, .length = 2.5F, .samples = samples}; },
        std::array{1e-4F, 0.02F, 0.7F, 6.0F},
        std::array{0.0F, 0.4F},
        std::array{1U, 7U, 64U});
    const auto result = probe<std::array<float, 4>>("march_probe", segments.size(), segments);
    std::ranges::for_each(std::views::zip(segments, result), [](const auto& entry) static {
        const auto& [segment, actual] = entry;
        CAPTURE(segment.extinction, segment.slope, segment.samples);
        const auto extinction = double(segment.extinction);
        const auto slope = double(segment.slope);
        const auto length = double(segment.length);
        const double transmission = std::exp(-extinction * (length + (slope * length * length / 2)));
        CHECK_THAT(double(actual[0]), WithinRel(transmission, 1e-4) || WithinAbs(transmission, 1e-9));
        CHECK_THAT(double(actual[1]), WithinRel(3 * -std::expm1(-extinction * (length + (slope * length * length / 2))), 1e-3));
        CHECK_THAT(double(actual[3]), WithinRel(slope > 0 ? extinction * -std::expm1(-slope * length) / slope : extinction * length, 1e-4));
        const double thickness = extinction * length;
        CHECK((slope > 0 || std::abs(double(actual[2]) - ((1 / extinction) - (length / std::expm1(thickness)))) < 5e-3 * length));
    });
}

TEST_CASE_METHOD(shading::Probes, "Samples toward a lamp average to its scattered light at any step count", "[gpu][shading][medium]") {
    constexpr std::uint32_t draws = 65'536;
    constexpr float radius = 0.01F;
    constexpr float radiance = 1 / (std::numbers::pi_v<float> * radius * radius);
    metal_light light{};
    light.shape = metal_light_shape_sphere;
    light.center = {.x = 0.3F, .y = 0, .z = 4};
    light.across = {.x = radius, .y = 0, .z = 0};
    light.radiance = {.x = radiance, .y = radiance, .z = radiance};
    std::ranges::for_each(std::array{1U, 9U}, [&](std::uint32_t samples) {
        CAPTURE(samples);
        const shading_segment_input segment{.extinction = 0.4F, .slope = 0, .length = 10, .samples = samples};
        const auto result = probe<float>("lamp_scattering_probe", draws, std::array{light}, std::array{segment}, std::array{draws});
        constexpr std::size_t nodes = 200'000;
        const auto lit = std::views::indices(nodes) | std::views::transform([](std::size_t at) static {
            const double distance = 10 * (static_cast<double>(at) + 0.5) / nodes;
            return 0.4 * std::exp(-0.4 * distance) / (4 * std::numbers::pi * (0.09 + ((distance - 4) * (distance - 4)))) * 10 / nodes;
        });
        CHECK_THAT(std::reduce(result.begin(), result.end(), 0.0) / draws, WithinRel(std::ranges::fold_left(lit, 0.0, std::plus{}), 5e-3));
    });
}

}
