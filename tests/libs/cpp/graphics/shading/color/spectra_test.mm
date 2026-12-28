#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <vector>

#include "graphics/shading/dispatch.hpp"
#include "testing/tolerance.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lamp {
    lamp_emitter emitter;
    packed_float3 radiance;
    float glow;
    float tolerance;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A color returns from the spectrum rebuilt from it, a filter outside the gamut too", "[gpu][shading][spectra]") {
    const std::vector<std::array<float, 4>> colors{
        {0.18F, 0.18F, 0.18F, 1.0F},
        {0.9F, 0.1F, 0.05F, 1.0F},
        {0.7F, 0.21F, -0.03F, 1.0F},
        {0.648F, -0.019F, 0.012F, 1.0F},
        {-0.274F, 0.807F, -0.014F, 1.0F},
        {-0.143F, 0.25F, 0.55F, 1.0F}
    };
    const auto result = probe<std::array<float, 4>>("color_spectrum_probe", colors.size(), colors);
    std::ranges::for_each(std::views::zip(colors, result), [](const auto& entry) static {
        const auto& [color, actual] = entry;
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(color, test::Tolerance{4e-3}));
    });
}

TEST_CASE_METHOD(shading::Probes, "A brightened sheet glows by the ultraviolet of its lamp, not by its brightness", "[gpu][shading][spectra]") {
    constexpr fluorescence brightener{.color = {0.0F, 0.1F, 1.0F}, .yield = 1.0F, .center = 0.375F, .width = 0.02F};
    constexpr packed_float3 white{1.0F, 1.0F, 1.0F};
    constexpr metal_sampled_spectrum above_violet{.shortest = 0.44F, .interval = 0.02F, .values = {1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F}};
    const std::array lamps{
        Lamp{.emitter = {.spectrum = lamp_spectrum_daylight, .temperature = 6504.0F, .sampled = {}}, .radiance = white, .glow = 1.0F, .tolerance = 0.0F},
        Lamp{.emitter = {.spectrum = lamp_spectrum_color, .temperature = 0.0F, .sampled = {}}, .radiance = white, .glow = 1.0F, .tolerance = 0.03F},
        Lamp{.emitter = {.spectrum = lamp_spectrum_color, .temperature = 0.0F, .sampled = {}}, .radiance = {1.0F, 0.0F, 0.0F}, .glow = 0.05F, .tolerance = 0.05F},
        Lamp{.emitter = {.spectrum = lamp_spectrum_thermal, .temperature = 2856.0F, .sampled = {}}, .radiance = white, .glow = 0.168F, .tolerance = 0.025F},
        Lamp{.emitter = {.spectrum = lamp_spectrum_sampled, .temperature = 0.0F, .sampled = above_violet}, .radiance = white, .glow = 0.0F, .tolerance = 0.0F}
    };
    const auto inputs =
        lamps | std::views::transform([](const Lamp& lamp) static { return shading_lamp_input{.lamp = lamp.emitter, .body = brightener, .radiance = lamp.radiance}; }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("fluorescence_probe", inputs.size(), inputs);
    const auto daylit = result.front()[2];
    REQUIRE(daylit > 0.05F);
    std::ranges::for_each(std::views::zip(lamps, result), [daylit](const auto& entry) {
        const auto& [lamp, actual] = entry;
        CAPTURE(lamp.emitter.spectrum, lamp.emitter.temperature, daylit);
        CHECK_THAT(actual[2], Catch::Matchers::WithinAbs(double(lamp.glow * daylit), double(lamp.tolerance * daylit)));
    });
}

}
