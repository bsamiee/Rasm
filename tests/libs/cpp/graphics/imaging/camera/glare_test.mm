#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>

#include "graphics/imaging/camera/glare.h"
#include "metal/operation.hpp"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Glare moves the light of a lamp and adds none, in the middle and at the border", "[gpu][camera]") {
    const auto [across, down] = GENERATE(table<std::uint32_t, std::uint32_t>({{165U, 127U}, {168U, 130U}, {1U, 127U}, {0U, 0U}}));
    CAPTURE(across, down);
    @autoreleasepool {
        const test::metal::Operation_stage stage{330U, 255U};
        imaging_glare_cause cause{.kind = imaging_glare_kind_halo};
        cause.halo = {.share = {0.5F, 0.5F, 0.5F}, .reach = {0.15F, 0.15F, 0.15F}, .core = 0.01F, .falloff = 0.4F};
        const imaging_glare_scene glare{.glare = {.tint = {1.0F, 1.0F, 1.0F}}, .causes = {.first = &cause, .count = 1U}};
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto light = x == across && y == down ? 1000.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const auto picture = stage.picture(imaging_glare_plan, glare, imaging_glare_role_picture, {{.role = imaging_glare_role_scene, .object = scene}});
        const auto sum = std::ranges::fold_left(picture, 0.0, [](double held, const std::array<float, 4>& pixel) static { return held + double{pixel[1]}; });
        CHECK_THAT(sum, Catch::Matchers::WithinRel(1000.0, 0.01));
    }
}

}
