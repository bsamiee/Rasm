#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <iterator>
#include <ranges>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/dispatch.hxx"
#include "graphics/shading/probes.h"
#include "testing/tolerance.hxx"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lamp {
    shading_lamp emitter;
    packed_float3 radiance;
    float glow;
    float tolerance;
};

struct Shown {
    std::array<float, shading_spectral_bands> chip;
    shading_lamp lamp;
    std::array<float, 4> color;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "A color returns from the spectrum rebuilt from it, a filter outside the gamut too", "[gpu][shading][spectra]") {
    const std::vector<std::array<float, 4>> colors{
        {0.18F, 0.18F, 0.18F, 1.0F}, {0.9F, 0.1F, 0.05F, 1.0F}, {0.7F, 0.21F, -0.03F, 1.0F}, {0.648F, -0.019F, 0.012F, 1.0F}, {-0.274F, 0.807F, -0.014F, 1.0F}, {-0.143F, 0.25F, 0.55F, 1.0F}
    };
    const auto result = probe<std::array<float, 4>>("color_spectrum_probe", colors.size(), colors);
    std::ranges::for_each(std::views::zip(colors, result), [](const auto& entry) static {
        const auto& [color, actual] = entry;
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(color, test::Tolerance{4e-3}));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A chip of a chart takes under each lamp the color its measured spectrum has there", "[gpu][shading][spectra]") {
    constexpr std::array blue_sky{0.3264F, 0.3202F, 0.2798F, 0.2346F, 0.1879F, 0.1528F, 0.1415F, 0.1432F};
    constexpr std::array purplish_blue{0.3561F, 0.3786F, 0.2536F, 0.1451F, 0.0977F, 0.0849F, 0.0847F, 0.0926F};
    constexpr std::array orange_yellow{0.0643F, 0.0667F, 0.087F, 0.1969F, 0.4179F, 0.5463F, 0.6352F, 0.6447F};
    constexpr std::array cyan{0.289F, 0.3938F, 0.4354F, 0.3432F, 0.1996F, 0.1079F, 0.0784F, 0.0736F};
    const std::array rows{
        Shown{.chip = cyan, .lamp = shading_lamp_incandescent, .color = {0.0904F, 0.1836F, 0.0986F, 1.0F}},
        Shown{.chip = cyan, .lamp = shading_lamp_led_warm, .color = {0.1073F, 0.1675F, 0.1069F, 1.0F}},
        Shown{.chip = cyan, .lamp = shading_lamp_fluorescent_neutral, .color = {0.0647F, 0.1969F, 0.2094F, 1.0F}},
        Shown{.chip = cyan, .lamp = shading_lamp_sodium_high_pressure, .color = {0.2107F, 0.0842F, 0.0335F, 1.0F}},
        Shown{.chip = orange_yellow, .lamp = shading_lamp_incandescent, .color = {1.312F, 0.2981F, -0.038F, 1.0F}},
        Shown{.chip = orange_yellow, .lamp = shading_lamp_led_warm, .color = {1.2692F, 0.3248F, -0.0397F, 1.0F}},
        Shown{.chip = purplish_blue, .lamp = shading_lamp_sodium_low_pressure, .color = {0.2399F, 0.0472F, -0.0107F, 1.0F}},
        Shown{.chip = blue_sky, .lamp = shading_lamp_sodium_low_pressure, .color = {0.4141F, 0.0815F, -0.0184F, 1.0F}}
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

TEST_CASE_METHOD(graphics::shading::Probes, "A brightened sheet glows by the ultraviolet of its lamp, not by its brightness", "[gpu][shading][spectra]") {
    static constexpr shading_fluorescence brightener{.color = {.x = 0.0F, .y = 0.1F, .z = 1.0F}, .yield = 1.0F, .center = 0.375F, .width = 0.02F};
    constexpr packed_float3 white{.x = 1.0F, .y = 1.0F, .z = 1.0F};
    const std::array lamps{
        Lamp{.emitter = {.spectrum = shading_lamp_spectrum_daylight, .temperature = 6504.0F, .sampled = {}}, .radiance = white, .glow = 1.0F, .tolerance = 0.0F},
        Lamp{.emitter = {.spectrum = shading_lamp_spectrum_color, .temperature = 0.0F, .sampled = {}}, .radiance = {.x = 1.0F, .y = 0.0F, .z = 0.0F}, .glow = 0.05F, .tolerance = 0.05F},
        Lamp{.emitter = {.spectrum = shading_lamp_spectrum_thermal, .temperature = 2856.0F, .sampled = {}}, .radiance = white, .glow = 0.168F, .tolerance = 0.025F}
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
