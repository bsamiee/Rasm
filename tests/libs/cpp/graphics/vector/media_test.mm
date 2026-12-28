#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <cstddef>
#include <numbers>

#include "graphics/vector/media.h"
#include "graphics/vector/paths.h"
#include "metal/image.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr vector_page copy_paper{
    .across = {.x = 1, .y = 0, .z = 0},
    .down = {.x = 0, .y = 1, .z = 0},
    .unit = 1,
    .space = vector_page_space_drawing,
    .tooth = {.height = 3.0e-6F, .size = {4.0e-4F, 4.0e-4F}, .detail = 5, .roughness = 0.71F}
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Graphite covers copy paper in proportion to load over hardness", "[gpu][vector][media]") {
    const auto [hardness, compliance] = GENERATE(table<double, float>({{1.1e9, 0.0264F}, {8.84e8, 0.0328F}, {6.0e8, 0.0484F}}));
    constexpr double newtons = 0.25 * 9.81;
    constexpr double radius = 0.15e-3;
    constexpr double spread = 6.6;
    constexpr std::size_t side = 512;
    constexpr float pixel = 5.0e-5F;
    const vector_medium medium{.compliance = compliance, .response = 1, .softness = 2.0e-7F, .grain_size = {1, 1}, .pigment = 0.3F, .rim_reach = 1};
    const vector_deposit_request request{.frame = {.rows = {{pixel, 0}, {0, pixel}, {0, 0}}}, .color = {0, 0, 0, 1}, .length = side * pixel, .stroke = 0};
    const auto covered = imaging::with_image(side, side, [&](const imaging::Image& image) {
        return std::ranges::fold_left(image.pass({
                                          .entry = "vector_deposit",
                                          .grid = image.extent,
                                          .buffers =
                                              {{.index = 0U, .buffer = image.uniform(medium)},
                                                  {.index = 1U, .buffer = image.uniform(copy_paper)},
                                                  {.index = 2U, .buffer = image.uniform(request)},
                                                  {.index = 3U, .buffer = image.uniform(vector_pen_sample{})}},
                                          .textures =
                                              {{.index = 1U, .texture = nil},
                                                  {.index = 2U, .texture = nil},
                                                  {.index = 3U, .texture = image.solid({1, 1, 0, 0})},
                                                  {.index = 4U, .texture = nil},
                                                  {.index = 5U, .texture = nil},
                                                  {.index = 6U, .texture = nil}},
                                      }),
                   0.0,
                   [](double sum, const auto& texel) static { return sum + static_cast<double>(texel[3]); })
               / double{side * side};
    });
    CAPTURE(hardness, covered);
    CHECK_THAT(covered, Catch::Matchers::WithinRel(spread * newtons / (hardness * std::numbers::pi * radius * radius), 0.1));
}

}
