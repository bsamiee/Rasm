#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>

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
        const imaging_glare_scene glare{.glare = {.tint = {1.0F, 1.0F, 1.0F}}, .causes = {.first = &cause, .count = 1U}, .strength = 1.0F, .size = 1.0F};
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto light = x == across && y == down ? 1000.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const auto picture = stage.picture(imaging_glare_plan, glare, imaging_glare_role_picture, {{.role = imaging_glare_role_scene, .object = scene}});
        const auto sum = std::ranges::fold_left(picture, 0.0, [](double held, const std::array<float, 4>& pixel) static { return held + double{pixel[1]}; });
        CHECK_THAT(sum, Catch::Matchers::WithinRel(1000.0, 0.01));
    }
}

TEST_CASE("A part of a picture glows as it does in the whole one, with the light from afar taken from a small copy", "[gpu][camera]") {
    @autoreleasepool {
        constexpr std::uint32_t halvings = 2U;
        constexpr metal_grid_origin whole{.x = 512U, .y = 256U};
        constexpr metal_grid_origin origin{.x = 160U, .y = 64U};
        constexpr std::uint32_t margin = 64U;
        const test::metal::Operation_stage stage{whole.x, whole.y};
        const test::metal::Operation_stage copy{whole.x >> halvings, whole.y >> halvings};
        const test::metal::Operation_stage part{256U, 192U};
        imaging_glare_cause cause{.kind = imaging_glare_kind_halo};
        cause.halo = {.share = {0.5F, 0.5F, 0.5F}, .reach = {0.8F, 0.8F, 0.8F}, .core = 0.01F, .falloff = 0.4F};
        const imaging_glare_scene glare{.glare = {.tint = {1.0F, 1.0F, 1.0F}}, .causes = {.first = &cause, .count = 1U}, .strength = 1.0F, .size = 1.0F};
        auto far = glare;
        far.halvings = halvings;
        far.whole = whole;
        auto seen = far;
        seen.origin = origin;
        const auto lamp = [](std::uint32_t x, std::uint32_t y) static {
            const auto light = (x >= 60U && x < 64U && y >= 40U && y < 44U) || (x >= 280U && x < 284U && y >= 160U && y < 164U) ? 60.0F : 0.05F;
            return std::array{light, light, light, 1.0F};
        };
        const auto drawn = stage.picture(imaging_glare_plan, glare, imaging_glare_role_picture, {{.role = imaging_glare_role_scene, .object = stage.plane(lamp)}});
        const auto afar = copy.picture(imaging_glare_plan, far, imaging_glare_role_far, {{.role = imaging_glare_role_scene, .object = copy.plane([&](std::uint32_t x, std::uint32_t y) {
                                                                                              return lamp(x << halvings, y << halvings);
                                                                                          })}});
        const auto near = part.picture(imaging_glare_plan,
            seen,
            imaging_glare_role_picture,
            {{.role = imaging_glare_role_scene, .object = part.plane([&](std::uint32_t x, std::uint32_t y) { return lamp(x + origin.x, y + origin.y); })},
                {.role = imaging_glare_role_far, .object = part.plane(copy.size, [&](std::uint32_t x, std::uint32_t y) { return afar[y * copy.size.width + x]; })}});
        const auto apart = std::ranges::max(std::views::indices((part.size.height - 2U * margin) * (part.size.width - 2U * margin)) | std::views::transform([&](std::uint32_t at) {
            const auto x = margin + at % (part.size.width - 2U * margin);
            const auto y = margin + at / (part.size.width - 2U * margin);
            const auto expected = double{drawn[(y + origin.y) * whole.x + x + origin.x][1]};
            return std::abs(double{near[y * part.size.width + x][1]} - expected) / expected;
        }));
        CHECK(apart < 0.05);
    }
}

}
