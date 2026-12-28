#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <utility>
#include <vector>

#include "graphics/imaging/camera/glare.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t width = 330U;
constexpr std::uint32_t height = 255U;

auto halo(float share, float reach) -> imaging_glare_cause {
    return {.kind = imaging_glare_kind_halo, .halo = {.share = {share, share, share}, .reach = {reach, reach, reach}, .core = 0.01F, .falloff = 0.4F}};
}

auto spread(const imaging_glare_cause& cause, auto scene) -> std::vector<std::array<float, 4>> {
    const Operation_stage stage{width, height};
    const imaging_glare_scene glare{.glare = {.tint = {1.0F, 1.0F, 1.0F}}, .causes = {.first = &cause, .count = 1U}};
    return stage.picture(imaging_glare_plan, glare, imaging_glare_role_picture, {{.role = imaging_glare_role_scene, .object = stage.plane(std::move(scene))}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Glare leaves an even picture even, up to its border", "[gpu][camera]") {
    @autoreleasepool {
        const auto reach = GENERATE(0.05F, 0.4F, 2.0F);
        CAPTURE(reach);
        constexpr std::array even{0.8F, 0.4F, 0.2F, 1.0F};
        const auto picture = spread(halo(0.3F, reach), [&](std::uint32_t, std::uint32_t) { return even; });
        std::ranges::for_each(picture, [&](const std::array<float, 4>& pixel) { CHECK_THAT(pixel, Catch::Matchers::RangeEquals(even, test::Tolerance{.relative = 0.004})); });
    }
}

TEST_CASE("Glare moves the light of a lamp and adds none, in the middle and at the border", "[gpu][camera]") {
    @autoreleasepool {
        const auto lamp = GENERATE(table<std::uint32_t, std::uint32_t>({{165U, 127U}, {168U, 130U}, {1U, 127U}, {0U, 0U}}));
        CAPTURE(std::get<0>(lamp), std::get<1>(lamp));
        const auto picture = spread(halo(0.5F, 0.15F), [&](std::uint32_t x, std::uint32_t y) {
            const float light = std::pair{x, y} == std::pair{std::get<0>(lamp), std::get<1>(lamp)} ? 1000.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const auto sum = std::ranges::fold_left(picture, 0.0, [](double held, const std::array<float, 4>& pixel) static { return held + double{pixel[1]}; });
        CHECK_THAT(sum, Catch::Matchers::WithinRel(1000.0, 0.01));
    }
}

}
