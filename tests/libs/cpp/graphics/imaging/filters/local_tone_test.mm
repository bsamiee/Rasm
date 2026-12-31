#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/local_tone.h"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 256;
constexpr float gray = 0.18F;

// --- [FIXTURES] ------------------------------------------------------------------------

auto toned(const test::metal::Operation_stage& stage, id<MTLTexture> scene, float reach, packed_float2 lift) -> std::vector<std::array<float, 4>> {
    const imaging_tone_by_area settings{
        .tone =
            {.light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
                .pivot = std::log2(gray),
                .contrast = {1.0F, 1.0F},
                .lift = lift,
                .reach = reach,
                .detail = {1.0F, 1.0F},
                .edge = 1.0F,
                .darkest = -9.0F,
                .brightest = 6.0F},
        .area = 0.25F
    };
    return stage.picture(imaging_local_tone_plan, settings, imaging_local_tone_role_picture, {{.role = imaging_local_tone_role_scene, .object = scene}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Local tone without a change returns every pixel exactly", "[gpu][filters]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t) static {
            const float light = gray * (x < side / 2U ? 0.125F : 8.0F);
            return std::array{light, light, 0.5F * gray, 0.5F};
        });
        CHECK(toned(stage, scene, 2.0F, packed_float2{0.0F, 0.0F}) == test::metal::texels(scene));
    });
}

TEST_CASE("Shadows and highlights take half of their lift at its reach, evenly up to the edge between them", "[gpu][filters]") {
    const auto reach = GENERATE(2.75F, 3.0F, 3.4F);
    const auto lift = GENERATE(0.0F, -2.0F);
    CAPTURE(reach, lift);
    test::metal::with_stage(side, side, [&](const test::metal::Operation_stage& stage) {
        const auto stops = [reach](std::uint32_t x) { return x < side / 2U ? -reach : reach; };
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t) {
            const float light = gray * std::exp2(stops(x));
            return std::array{light, light, light, 1.0F};
        });
        const auto actual = toned(stage, scene, reach, packed_float2{2.0F, lift});
        std::ranges::for_each(std::views::indices(side), [&](std::uint32_t x) {
            CAPTURE(x);
            const float gained = std::log2(actual[side / 2U * side + x][1] / gray) - stops(x);
            CHECK_THAT(double{gained}, Catch::Matchers::WithinAbs(x < side / 2U ? 1.0 : 0.5 * double{lift}, 0.02));
        });
    });
}

}
