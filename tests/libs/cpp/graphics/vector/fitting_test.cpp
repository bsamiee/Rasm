#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstddef>
#include <numbers>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/vector/outlines.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/scrolls.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A circle drawn by hand takes the time people take for it", "[vector]") {
    const auto [length, seconds] = GENERATE(table<double, double>({{0.01, 0.27}, {0.02, 0.31}, {0.05, 0.50}}));
    CAPTURE(length);
    const auto radius = static_cast<float>(length / (2 * std::numbers::pi));
    constexpr auto weight = std::numbers::sqrt2_v<float> / 2;
    constexpr std::array verbs{vector_verb_move, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_close};
    constexpr std::array weights{weight, weight, weight, weight};
    const std::array<packed_float2, 9> points{{{radius, 0}, {radius, radius}, {0, radius}, {-radius, radius}, {-radius, 0}, {-radius, -radius}, {0, -radius}, {radius, -radius}, {radius, 0}}};
    constexpr vector_path path{.verb_count = 6U, .seed = 7U};
    const vector_paths circle{
        .paths = &path,
        .path_count = 1U,
        .verbs = verbs.data(),
        .verb_count = verbs.size(),
        .points = points.data(),
        .point_count = points.size(),
        .weights = weights.data(),
        .weight_count = weights.size()
    };
    const vector_hand hand{.unit = 1, .duration = 0.305F, .lengthening = 0.37F, .bending = 0.028F, .pace = {0.14F, 0.47F, 0.75F, 0.9F, 0.82F, 0.43F}, .pressure = 0.8F};
    const auto size = vector_paths_draw_by_hand(&circle, &hand, nullptr, 0U, nullptr);
    REQUIRE(size > 0U);
    std::vector<std::max_align_t> storage(size / sizeof(std::max_align_t) + 1U);
    REQUIRE(vector_paths_draw_by_hand(&circle, &hand, storage.data(), size, nullptr) == size);
    const auto& drawn = *static_cast<const vector_paths*>(__builtin_assume_aligned(storage.data(), alignof(vector_paths)));
    const auto samples = data::outcomes::borrowed(drawn.samples, drawn.sample_count);
    CHECK_THAT(samples.back().time, Catch::Matchers::WithinRel(seconds, 0.2));
}

TEST_CASE("The first stem stops where it enters the cutout in the panel", "[vector]") {
    constexpr std::array verbs{
        vector_verb_move, vector_verb_line, vector_verb_line, vector_verb_line, vector_verb_close, vector_verb_move, vector_verb_line, vector_verb_line, vector_verb_line, vector_verb_close
    };
    constexpr std::array<packed_float2, 8> corners{{{0, 0}, {40, 0}, {40, 24}, {0, 24}, {26, 2}, {36, 2}, {36, 22}, {26, 22}}};
    constexpr vector_path outline{.verb_count = verbs.size()};
    const vector_paths panel{.paths = &outline, .path_count = 1U, .verbs = verbs.data(), .verb_count = verbs.size(), .points = corners.data(), .point_count = corners.size()};
    constexpr vector_paths guide{};
    constexpr vector_scroll design{.width = 1, .clearance = 1, .angle = 1, .taper = 1, .axis = {1, 0}, .ranks = 1};
    const auto size = vector_paths_scroll(&design, &panel, &guide, nullptr, 0U, nullptr, 0U, nullptr, 0U, nullptr);
    std::vector<std::max_align_t> storage(size / sizeof(std::max_align_t) + 1U);
    REQUIRE(size > 0U);
    REQUIRE(vector_paths_scroll(&design, &panel, &guide, nullptr, 0U, nullptr, 0U, storage.data(), size, nullptr) == size);
    const auto& drawn = *static_cast<const vector_paths*>(__builtin_assume_aligned(storage.data(), alignof(vector_paths)));
    const auto samples = data::outcomes::borrowed(drawn.samples, drawn.sample_count);
    REQUIRE(samples.size() == 2UZ);
    CHECK_THAT(samples.front().place.x, Catch::Matchers::WithinAbs(0, double{1e-5F}));
    CHECK_THAT(samples.back().place.x, Catch::Matchers::WithinAbs(26, double{1e-5F}));
}
