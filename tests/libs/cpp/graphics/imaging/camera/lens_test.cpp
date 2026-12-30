#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/camera/lens.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The exposure a meter of the common constant 12.5 gives records a gray card as 0.18, whatever stop, time and speed it is split into", "[camera]") {
    const auto [f_number, seconds, blades, sensitivity] = GENERATE(table<float, float, float, float>({{1.4F, 0.002F, 0.0F, 100.0F}, {16.0F, 0.5F, 0.0F, 100.0F}, {5.6F, 0.004F, 0.5F, 3200.0F}}));
    CAPTURE(f_number, seconds, blades, sensitivity);
    const imaging_lens lens{
        .focus = {.focal_length = 0.15F, .f_number = f_number, .sensor_height = 0.12F, .distance = 1.0e+9F},
        .pupil = {.iris = {.blades = 6, .roundness = 1.0F, .squeeze = 1.0F, .circumradius = 1.0F}},
        .exposure = {.shutter = {.seconds = seconds, .opening = blades, .closing = blades}, .sensitivity = sensitivity, .transmission = 1.0F}
    };
    const auto open = double{seconds} * (1.0 - double{blades});
    const auto card = 12.5 * double{f_number} * double{f_number} / (open * double{sensitivity});
    CHECK_THAT(card * double{imaging_lens_exposed(lens)}, Catch::Matchers::WithinRel(0.18, 0.02));
}
