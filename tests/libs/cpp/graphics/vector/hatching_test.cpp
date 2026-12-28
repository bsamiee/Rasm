#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/vectors.h"
#include "graphics/vector/paths.h"

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float side = 100;
constexpr float radius = 20;
constexpr simd_double2 middle{50, 50};

struct Plate {
    static constexpr float weight = std::numbers::sqrt2_v<float> / 2;
    static constexpr float low = side / 2 - radius;
    static constexpr float high = side / 2 + radius;

    std::array<vector_verb, 10> verbs{
        vector_verb_move, vector_verb_line, vector_verb_line, vector_verb_line, vector_verb_close, vector_verb_move, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_conic
    };
    std::array<packed_float2, 13> points{
        {{0, 0}, {side, 0}, {side, side}, {0, side}, {high, side / 2}, {high, high}, {side / 2, high}, {low, high}, {low, side / 2}, {low, low}, {side / 2, low}, {high, low}, {high, side / 2}}
    };
    std::array<float, 4> weights{weight, weight, weight, weight};
    vector_path path{.verb_count = 10U, .sample_count = 0U, .seed = 0U, .revision = 0U};

    auto outline() const -> vector_paths {
        return {
            .paths = &path,
            .path_count = 1U,
            .verbs = verbs.data(),
            .verb_count = verbs.size(),
            .points = points.data(),
            .point_count = points.size(),
            .weights = weights.data(),
            .weight_count = weights.size()
        };
    }
};

struct Hatched_plate {
    std::vector<std::max_align_t> storage;

    static auto of(const Plate& plate, const vector_hatch& hatch) -> Hatched_plate {
        const auto area = plate.outline();
        const auto size = vector_paths_hatch(&hatch, 1U, &area, vector_fill_rule_evenodd, nullptr, 0U, nullptr);
        REQUIRE(size > 0U);
        Hatched_plate made{.storage = std::vector<std::max_align_t>(size / sizeof(std::max_align_t) + 1U)};
        REQUIRE(vector_paths_hatch(&hatch, 1U, &area, vector_fill_rule_evenodd, made.storage.data(), size, nullptr) == size);
        return made;
    }

    auto paths() const -> const vector_paths& { return *reinterpret_cast<const vector_paths*>(storage.data()); }

    auto lines() const -> std::vector<std::array<simd_double2, 2>> {
        std::vector<vector_curve> curves(vector_paths_outline(paths(), nullptr, nullptr, nullptr).curve_count);
        vector_paths_outline(paths(), curves.data(), nullptr, nullptr);
        return curves
               | std::views::transform([](const vector_curve& curve) static { return std::array{simd_double(simd_float2(curve.start)), simd_double(simd_float2(curve.end))}; })
               | std::ranges::to<std::vector>();
    }
};

auto on_outline(simd_double2 at) -> bool {
    const auto edge = std::min({std::abs(at.x), std::abs(at.y), std::abs(at.x - static_cast<double>(side)), std::abs(at.y - static_cast<double>(side))});
    return edge < 1e-3 || std::abs(simd_distance(at, middle) - static_cast<double>(radius)) < 1e-3;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A solid family covers a plate with a hole and stops on both outlines", "[vector]") {
    const vector_hatch hatch{.family = {.angle = 0.4F, .origin = {3, 7}, .spacing = 0.25F}};
    const auto lines = Hatched_plate::of(Plate{}, hatch).lines();
    CHECK(std::ranges::all_of(lines, [](const auto& line) static { return on_outline(line[0]) && on_outline(line[1]); }));
    const auto drawn = std::ranges::fold_left(lines, 0.0, [](double sum, const auto& line) static { return sum + simd_distance(line[0], line[1]); });
    const auto area = static_cast<double>(side * side) - std::numbers::pi * static_cast<double>(radius * radius);
    CHECK_THAT(drawn * static_cast<double>(hatch.family.spacing), Catch::Matchers::WithinRel(area, 1e-3));
}

TEST_CASE("A hatch started again some lines and repeats away draws the same strokes", "[vector]") {
    constexpr std::int32_t lines_away = 37;
    constexpr std::int32_t repeats_away = -11;
    const Plate plate{};
    const vector_hatch hatch{
        .family = {.angle = 0.3F, .spacing = 5, .shift = 2, .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .unevenness = 0.3F, .leaning = 0.02F, .pressure = {1, 1}}},
        .drift = 0.02F,
        .scatter = {0.05F, 0.05F},
        .bow = 0.01F,
        .same_side = 0.7F,
        .seed = 5
    };
    const auto& family = hatch.family;
    const float along = (static_cast<float>(repeats_away) * 0.85F * family.marks.length * family.spacing) + (static_cast<float>(lines_away) * family.shift);
    const float across = static_cast<float>(lines_away) * family.spacing;
    auto again = hatch;
    again.family.origin = {(along * std::cos(family.angle)) - (across * std::sin(family.angle)), (along * std::sin(family.angle)) + (across * std::cos(family.angle))};
    again.family.line = lines_away;
    again.family.repeat = repeats_away;
    const auto before = lines_over(plate, hatch);
    const auto after = lines_over(plate, again);
    REQUIRE_FALSE(before.empty());
    REQUIRE(after.size() == before.size());
    std::ranges::for_each(std::views::zip(before, after), [](const auto& pair) static {
        const auto& [first, second] = pair;
        CHECK(simd_distance(first[0], second[0]) < 1e-2);
        CHECK(simd_distance(first[1], second[1]) < 1e-2);
    });
}

TEST_CASE("Dashes and dots keep the places a drafting pattern gives them on every row", "[vector]") {
    const vector_hatch hatch{.family = {.angle = 0.4F, .origin = {3, 7}, .spacing = 3, .shift = 1.3F, .dashes = 4U, .lengths = {5, -2, 0, -2}}};
    const auto& family = hatch.family;
    const auto angle = static_cast<double>(family.angle);
    const simd_double2 heading{std::cos(angle), std::sin(angle)};
    const auto lines = Hatched_plate::of(Plate{}, hatch).lines();
    REQUIRE(!lines.empty());
    std::ranges::for_each(lines, [&](const auto& line) {
        const auto place = [&](simd_double2 at) {
            const auto away = at - simd_double(simd_float2(family.origin));
            const auto row = (heading.x * away.y - heading.y * away.x) / static_cast<double>(family.spacing);
            const auto along = (simd_dot(heading, away) - std::nearbyint(row) * static_cast<double>(family.shift)) / 9;
            return simd_double2{row - std::nearbyint(row), 9 * (along - std::floor(along + 1e-6))};
        };
        const auto start = place(line[0]);
        const auto end = place(line[1]);
        CAPTURE(line[0].x, line[0].y, start.x, start.y, end.y);
        CHECK(std::abs(start.x) < 1e-4);
        CHECK((std::abs(start.y) < 1e-3 || std::abs(start.y - 7) < 1e-3 || on_outline(line[0])));
        CHECK((std::abs(end.y - 5) < 1e-3 || std::abs(end.y - 7) < 1e-3 || on_outline(line[1])));
    });
}

TEST_CASE("Loose lines press and taper as the marks of their family do where they shade", "[vector]") {
    const auto [pressure, taper] = GENERATE(table<packed_float2, packed_float2>({{{0.2F, 0.0F}, {0.25F, 0.5F}}, {{0.5F, 0.1F}, {0.7F, 0.6F}}, {{0.4F, 0.6F}, {0.0F, 0.2F}}}));
    CAPTURE(pressure.x, pressure.y, taper.x, taper.y);
    std::array<vector_width, vector_marks_width_count> widths{};
    vector_marks_widths({.pressure = pressure, .taper = taper}, widths.data());
    CHECK(std::ranges::is_sorted(widths, std::ranges::less{}, &vector_width::position));
    const auto shaded = [](double from, double least, double over) static {
        const double share = over > 0 ? std::clamp(from / over, 0.0, 1.0) : 1.0;
        return least + (1 - least) * share * share * (3 - 2 * share);
    };
    std::ranges::for_each(std::views::iota(1, 100), [&](int step) {
        const double place = step / 100.0;
        const auto after = std::ranges::upper_bound(widths, static_cast<float>(place), std::ranges::less{}, &vector_width::position);
        const auto& to = after == widths.end() ? widths.back() : *after;
        const auto& from = after == widths.begin() ? widths.front() : *std::prev(after);
        const double span = static_cast<double>(to.position - from.position);
        const double drawn = std::lerp(static_cast<double>(from.left), static_cast<double>(to.left), span > 0 ? std::clamp((place - static_cast<double>(from.position)) / span, 0.0, 1.0) : 0.0);
        const double want = shaded(place, static_cast<double>(pressure.x), static_cast<double>(taper.x)) * shaded(1 - place, static_cast<double>(pressure.y), static_cast<double>(taper.y));
        CAPTURE(place);
        CHECK_THAT(drawn, Catch::Matchers::WithinAbs(want, 0.02));
    });
}

TEST_CASE("A pen that never lifts fills each stretch of a plate with one zigzag that turns on the outline", "[vector]") {
    vector_hatch hatch{.family = {.angle = 0.4F, .origin = {3, 7}, .spacing = 3}};
    const auto lifted = Hatched_plate::of(Plate{}, hatch).lines();
    hatch.joined = 1;
    hatch.rounding = 1;
    const auto joined = Hatched_plate::of(Plate{}, hatch);
    const auto lines = joined.lines();
    constexpr std::size_t stretches = 4;
    CHECK(joined.paths().path_count == stretches);
    CHECK(vector_paths_outline(joined.paths(), nullptr, nullptr, nullptr).contour_count == stretches);
    CHECK(lines.size() == 2U * lifted.size() - stretches);
    CHECK(std::ranges::all_of(lines, [](const auto& line) static { return on_outline(line[0]) && on_outline(line[1]); }));
}
