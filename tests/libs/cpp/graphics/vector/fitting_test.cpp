#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cstddef>
#include <numbers>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/vector/generated_paths.hxx"
#include "graphics/vector/outlines.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/scrolls.h"
#include "metal/drawing.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A circle drawn by hand takes the time people take for it", "[vector]") {
    const auto [length, seconds] = GENERATE(table<double, double>({{0.01, 0.27}, {0.02, 0.31}, {0.05, 0.50}}));
    CAPTURE(length);
    const auto radius = length / (2 * std::numbers::pi);
    const vector_hand hand{.unit = 1, .duration = 0.305F, .lengthening = 0.37F, .bending = 0.028F, .pace = {0.14F, 0.47F, 0.75F, 0.9F, 0.82F, 0.43F}, .pressure = 0.8F};
    const auto write = [&](const vector_paths& circle, void* room, std::size_t size) { return vector_paths_draw_by_hand(&circle, &hand, room, size, nullptr); };
    const auto elapsed = [](const vector_paths& drawn) static { return data::outcomes::borrowed(drawn.samples, drawn.sample_count).back().time; };
    const auto time = test::vector::generated(test::vector::Outline::circle(simd_double2{0, 0}, radius), write, elapsed, 7U);
    CHECK_THAT(time, Catch::Matchers::WithinRel(seconds, 0.2));
}

TEST_CASE("The first stem stops where it enters the cutout in the panel", "[vector]") {
    const auto panel = test::vector::Outline::rectangle(0, 0, 40, 24) + test::vector::Outline::rectangle(26, 2, 10, 20);
    constexpr vector_paths guide{};
    constexpr vector_scroll design{.width = 1, .clearance = 1, .angle = 1, .taper = 1, .axis = {1, 0}, .ranks = 1};
    const auto write = [&](const vector_paths& area, void* room, std::size_t size) { return vector_paths_scroll(&design, &area, &guide, nullptr, 0U, nullptr, 0U, room, size, nullptr); };
    test::vector::generated(panel, write, [](const vector_paths& drawn) static {
        const auto samples = data::outcomes::borrowed(drawn.samples, drawn.sample_count);
        REQUIRE(samples.size() == 2UZ);
        CHECK_THAT(samples.front().place.x, Catch::Matchers::WithinAbs(0, double{1e-5F}));
        CHECK_THAT(samples.back().place.x, Catch::Matchers::WithinAbs(26, double{1e-5F}));
    });
}
