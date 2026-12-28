#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/vectors.h"
#include "graphics/vector/fitting.h"
#include "graphics/vector/paths.h"

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr double rate = 240;
constexpr double shake = 0.4;

struct Hand_record {
    std::vector<packed_float2> points{};
    std::vector<vector_pen_sample> samples{};

    static auto of(std::size_t count, auto way) -> Hand_record {
        Hand_record made{};
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
            const auto time = static_cast<double>(index) / rate;
            const simd_double2 at = way(static_cast<double>(index)) + shake * simd_double2{std::sin(61 * time + 1), std::sin(73 * time)};
            made.points.push_back({static_cast<float>(at.x), static_cast<float>(at.y)});
            made.samples.push_back({.distance = 0, .pressure = 0.5F, .altitude = 1, .azimuth = 0, .roll = 0, .time = static_cast<float>(time), .values = {0, 0, 0, 0}});
        });
        return made;
    }
};

struct Stored_paths {
    std::vector<std::max_align_t> storage;

    static auto of(auto operation) -> Stored_paths {
        const std::size_t size = operation(nullptr, 0U);
        REQUIRE(size > 0U);
        Stored_paths made{.storage = std::vector<std::max_align_t>(size / sizeof(std::max_align_t) + 1U)};
        REQUIRE(operation(made.storage.data(), size) == size);
        return made;
    }

    auto paths() const -> const vector_paths& { return *reinterpret_cast<const vector_paths*>(storage.data()); }

    auto curves() const -> std::vector<vector_curve> {
        std::vector<vector_curve> made(vector_paths_outline(paths(), nullptr, nullptr, nullptr).curve_count);
        vector_paths_outline(paths(), made.data(), nullptr, nullptr);
        return made;
    }

    auto samples() const -> std::span<const vector_pen_sample> { return std::span{paths().samples, paths().sample_count}; }
};

auto fitted(const Hand_record& hand, const vector_smoothing& smoothing) -> Stored_paths {
    return Stored_paths::of([&](void* storage, std::size_t size) { return vector_paths_fit(hand.points.data(), hand.samples.data(), hand.points.size(), &smoothing, storage, size, nullptr); });
}

auto turn_at(const vector_curve& before, const vector_curve& after) -> double {
    const auto arriving = simd_double(simd_float2(before.end) - simd_float2(before.end_control));
    const auto leaving = simd_double(simd_float2(after.start_control) - simd_float2(after.start));
    return std::abs(std::atan2(arriving.x * leaving.y - arriving.y * leaving.x, simd_dot(arriving, leaving)));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A sampled corner stays a corner at any window, and the way to it runs clean", "[vector]") {
    const auto window = GENERATE(0.0F, 0.1F, 0.4F, 2.0F);
    CAPTURE(window);
    constexpr simd_double2 corner{120, 0};
    const auto hand = Hand_record::of(241U, [&](double index) { return index < 120 ? simd_double2{index, 0} : corner + (index - 120) * simd_double2{0, 1}; });
    const auto made = fitted(hand, {.window = window, .trimmed = 0, .returned = 0, .corner = 0.8F, .tolerance = 0.5F, .closed = 0U});
    const auto curves = made.curves();
    const auto turns = curves | std::views::adjacent_transform<2>([](const vector_curve& before, const vector_curve& after) static { return turn_at(before, after) > 1; });
    CHECK(std::ranges::count(turns, true) == 1);
    const auto sharp = std::ranges::min_element(curves, {}, [&](const vector_curve& curve) { return simd_distance(simd_double(simd_float2(curve.end)), corner); });
    CHECK(simd_distance(simd_double(simd_float2(sharp->end)), corner) < 2);
    CHECK(curves.size() <= (window >= 0.4F ? 8U : 64U));
}

TEST_CASE("Samples of a fitted circle keep their time and pressure and lie at their distance around it", "[vector]") {
    constexpr double radius = 80;
    constexpr std::size_t count = 481U;
    const auto hand = Hand_record::of(count, [](double index) static { return radius * simd_double2{std::cos(2 * std::numbers::pi * index / 480), std::sin(2 * std::numbers::pi * index / 480)}; });
    const auto made = fitted(hand, {.window = 0.3F, .trimmed = 0, .returned = 0, .corner = 0.8F, .tolerance = 0.2F, .closed = 0U});
    const auto samples = made.samples();
    REQUIRE(samples.size() == count);
    CHECK(std::ranges::equal(samples, hand.samples, {}, &vector_pen_sample::time, &vector_pen_sample::time));
    CHECK(std::ranges::is_sorted(samples, {}, &vector_pen_sample::distance));
    CHECK_THAT(samples.back().distance, Catch::Matchers::WithinRel(2 * std::numbers::pi * radius, 0.01));
    CHECK_THAT(samples[count / 2U].distance, Catch::Matchers::WithinRel(std::numbers::pi * radius, 0.01));
}

TEST_CASE("A path drawn by hand presses as the time since it landed says, whatever its length", "[vector]") {
    const auto length = GENERATE(0.01F, 0.1F);
    CAPTURE(length);
    const std::array verbs{vector_verb_move, vector_verb_line};
    const std::array<packed_float2, 2> points{{{0, 0}, {length, 0}}};
    const vector_path path{.verb_count = 2U, .sample_count = 0U, .seed = 7U, .revision = 0U};
    const vector_paths line{.paths = &path, .path_count = 1U, .verbs = verbs.data(), .verb_count = 2U, .points = points.data(), .point_count = 2U};
    const vector_hand hand{
        .unit = 1, .duration = 0.7F, .lengthening = 0.27F, .pace = {0.14F, 0.47F, 0.75F, 0.9F, 0.82F, 0.43F}, .pressure = 0.8F, .landing = 0.19F, .settling = 0.2F, .lifting = 0.45F, .release = 0.02F
    };
    const auto made = Stored_paths::of([&](void* storage, std::size_t size) { return vector_paths_draw_by_hand(&line, &hand, storage, size, nullptr); });
    const auto samples = made.samples();
    CHECK_THAT(samples.back().time, Catch::Matchers::WithinRel(0.7 * std::pow(static_cast<double>(length) / 0.1, 0.27), 1e-4));
    CHECK_THAT(samples.back().distance, Catch::Matchers::WithinRel(static_cast<double>(length), 1e-4));
    std::ranges::for_each(std::array{std::array{0.05, 0.62}, std::array{0.1, 0.87}, std::array{0.2, 1.0}}, [&](const std::array<double, 2>& measured) {
        const auto near = std::ranges::min_element(samples, {}, [&](const vector_pen_sample& sample) { return std::abs(static_cast<double>(sample.time) - measured[0]); });
        CHECK_THAT(near->pressure, Catch::Matchers::WithinAbs(0.8 * measured[1], 0.03));
    });
}

TEST_CASE("A circle drawn by hand takes the time people take for it", "[vector]") {
    const auto [length, seconds] = GENERATE(table<double, double>({{0.01, 0.27}, {0.02, 0.31}, {0.05, 0.50}}));
    CAPTURE(length);
    const auto radius = static_cast<float>(length / (2 * std::numbers::pi));
    constexpr auto weight = std::numbers::sqrt2_v<float> / 2;
    const std::array verbs{vector_verb_move, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_close};
    const std::array<packed_float2, 9> points{{{radius, 0}, {radius, radius}, {0, radius}, {-radius, radius}, {-radius, 0}, {-radius, -radius}, {0, -radius}, {radius, -radius}, {radius, 0}}};
    const std::array weights{weight, weight, weight, weight};
    const vector_path path{.verb_count = 6U, .sample_count = 0U, .seed = 7U, .revision = 0U};
    const vector_paths circle{.paths = &path, .path_count = 1U, .verbs = verbs.data(), .verb_count = 6U, .points = points.data(), .point_count = 9U, .weights = weights.data(), .weight_count = 4U};
    const vector_hand hand{.unit = 1, .duration = 0.305F, .lengthening = 0.37F, .bending = 0.028F, .pace = {0.14F, 0.47F, 0.75F, 0.9F, 0.82F, 0.43F}, .pressure = 0.8F};
    const auto made = Stored_paths::of([&](void* storage, std::size_t size) { return vector_paths_draw_by_hand(&circle, &hand, storage, size, nullptr); });
    CHECK_THAT(made.samples().back().time, Catch::Matchers::WithinRel(seconds, 0.2));
}
