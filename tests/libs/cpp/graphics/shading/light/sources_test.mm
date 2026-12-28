#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>

#include "graphics/shading/dispatch.hpp"

extern "C" {
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/sources.h"
}

namespace {

using Catch::Matchers::WithinRel;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rig {
    std::array<metal_light, 2> lamps;
    lamp_emitter sodium;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lit(float daylight, float sodium) -> Rig {
    const auto lamp = [](float level, std::uint32_t emitter) {
        return metal_light{.shape = metal_light_shape_distant, .center = {.x = 0, .y = 0, .z = 1}, .angular_radius = 0.1F, .radiance = {.x = level, .y = level, .z = level}, .emitter = emitter};
    };
    lamp_emitter emitter{.spectrum = lamp_spectrum_sampled, .temperature = 0, .sampled = {.shortest = 0.582F, .interval = 0.001F, .values = {}}};
    emitter.sampled.values[7] = 1;
    return {.lamps = {lamp(daylight, 0), lamp(sodium, 1)}, .sodium = emitter};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A brightener glows under daylight and stays dark under sodium of the same strength", "[gpu][shading][lamps]") {
    constexpr std::uint32_t count = 2;
    constexpr fluorescence brightener{.color = {.x = 0.3F, .y = 0.4F, .z = 1}, .yield = 1, .center = 0.375F, .width = 0.02F};
    const auto seen = [&](const Rig& rig) { return probe<std::array<float, 4>>("excited_probe", 1, std::array{rig}, std::array{brightener}, std::array{count}).front(); };
    const auto daylight = seen(lit(1, 0));
    const auto sodium = seen(lit(0, 1));
    CHECK_THAT(double(sodium[3]), WithinRel(double(daylight[3]), 1e-5));
    CHECK(daylight[2] > 0.01F * daylight[3]);
    CHECK(sodium[2] == 0);
}

}
