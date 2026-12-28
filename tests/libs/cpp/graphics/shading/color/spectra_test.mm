#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <iterator>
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

struct Shown {
    std::array<float, metal_spectral_bands> chip;
    lamp_emitter lamp;
    std::array<float, 4> color;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A color returns from the spectrum rebuilt from it, a filter outside the gamut too", "[gpu][shading][spectra]") {
    const std::vector<std::array<float, 4>> colors{
        {0.18F, 0.18F, 0.18F, 1.0F}, {0.9F, 0.1F, 0.05F, 1.0F}, {0.7F, 0.21F, -0.03F, 1.0F}, {0.648F, -0.019F, 0.012F, 1.0F}, {-0.274F, 0.807F, -0.014F, 1.0F}, {-0.143F, 0.25F, 0.55F, 1.0F}
    };
    const auto result = probe<std::array<float, 4>>("color_spectrum_probe", colors.size(), colors);
    std::ranges::for_each(std::views::zip(colors, result), [](const auto& entry) static {
        const auto& [color, actual] = entry;
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(color, test::Tolerance{4e-3}));
    });
}

TEST_CASE_METHOD(shading::Probes, "A chip of a chart takes under each lamp the color its measured spectrum has there", "[gpu][shading][spectra]") {
    constexpr std::array blue_sky{0.3264F, 0.3252F, 0.2909F, 0.2408F, 0.1951F, 0.1568F, 0.1425F, 0.1432F};
    constexpr std::array purplish_blue{0.3528F, 0.3911F, 0.2856F, 0.1554F, 0.1029F, 0.0862F, 0.084F, 0.0924F};
    constexpr std::array orange_yellow{0.0641F, 0.0666F, 0.0741F, 0.1726F, 0.3895F, 0.5264F, 0.6255F, 0.6442F};
    constexpr std::array cyan{0.2817F, 0.3752F, 0.4405F, 0.3595F, 0.2198F, 0.118F, 0.0821F, 0.0738F};
    const std::array rows{
        Shown{.chip = cyan, .lamp = lamp_incandescent, .color = {0.0904F, 0.1836F, 0.0986F, 1.0F}},
        Shown{.chip = cyan, .lamp = lamp_led_warm, .color = {0.1073F, 0.1675F, 0.1069F, 1.0F}},
        Shown{.chip = cyan, .lamp = lamp_fluorescent_neutral, .color = {0.0647F, 0.1969F, 0.2094F, 1.0F}},
        Shown{.chip = cyan, .lamp = lamp_sodium_high_pressure, .color = {0.2107F, 0.0842F, 0.0335F, 1.0F}},
        Shown{.chip = orange_yellow, .lamp = lamp_incandescent, .color = {1.312F, 0.2981F, -0.038F, 1.0F}},
        Shown{.chip = orange_yellow, .lamp = lamp_led_warm, .color = {1.2692F, 0.3248F, -0.0397F, 1.0F}},
        Shown{.chip = purplish_blue, .lamp = lamp_sodium_low_pressure, .color = {0.2399F, 0.0472F, -0.0107F, 1.0F}},
        Shown{.chip = blue_sky, .lamp = lamp_sodium_low_pressure, .color = {0.4141F, 0.0815F, -0.0184F, 1.0F}}
    };
    const auto inputs = rows | std::views::transform([](const Shown& row) static {
        shading_shown_input input{.light = shading_lamp_rendering(row.lamp), .bands = {}};
        std::ranges::copy(row.chip, std::begin(input.bands));
        return input;
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("shown_probe", inputs.size(), inputs);
    std::ranges::for_each(std::views::zip(rows, result), [](const auto& entry) static {
        const auto& [row, actual] = entry;
        CAPTURE(row.chip, row.lamp.spectrum, row.lamp.temperature, actual);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(row.color, test::Tolerance{0.025}));
    });
}

TEST_CASE("White is white by day, and under every lamp to an eye used to it", "[shading][spectra]") {
    const auto viewed = GENERATE(values<Viewing_lamp>(
        {{.emitter = lamp_daylight, .adaptation = 0.0F},
            {.emitter = lamp_incandescent, .adaptation = 1.0F},
            {.emitter = lamp_led_warm, .adaptation = 1.0F},
            {.emitter = lamp_fluorescent_neutral, .adaptation = 1.0F},
            {.emitter = lamp_sodium_high_pressure, .adaptation = 1.0F},
            {.emitter = lamp_sodium_low_pressure, .adaptation = 1.0F}}));
    CAPTURE(viewed.emitter.spectrum, viewed.emitter.temperature);
    const auto [red, green, blue] = shading_lamp_viewed(viewed).color;
    CHECK_THAT((std::array{red.x + green.x + blue.x, red.y + green.y + blue.y, red.z + green.z + blue.z}), Catch::Matchers::RangeEquals(std::array{1.0F, 1.0F, 1.0F}, test::Tolerance{1e-3}));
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
