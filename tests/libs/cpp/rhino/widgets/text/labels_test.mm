#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "testing/string_makers.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Offscreen labels lose their place and equal priorities keep drawing order", "[rhino][display]") {
    constexpr auto accepted = Verdict::accepted;
    constexpr auto refused = Verdict::refused;
    const auto [rotation, expected] = GENERATE(table<std::ptrdiff_t, std::array<Verdict, 12>>(
        {{0, {accepted, refused, accepted, refused, accepted, accepted, refused, accepted, refused, refused, refused, accepted}},
            {1, {refused, accepted, refused, refused, accepted, accepted, refused, accepted, refused, refused, refused, accepted}},
            {7, {accepted, refused, accepted, refused, accepted, accepted, refused, accepted, refused, refused, refused, accepted}}}));
    CAPTURE(rotation);
    const auto candidate = [](double left, double top, double width, std::int32_t priority, bool stands = false) static {
        return Candidate{.anchor = {.box = ON_BoundingBox{ON_3dPoint{left, top, 0.0}, ON_3dPoint{left + width, top + width, 0.0}}}, .priority = priority, .stands = stands};
    };
    std::array candidates{
        candidate(-135.0, -1.0, 12.0, 4),
        candidate(-130.0, -1.0, 12.0, 4),
        candidate(-118.0, 3.0, 20.0, 2),
        candidate(127.0, 127.0, 2.0, 3),
        candidate(128.0, 128.0, 4.0, 5),
        candidate(1'000.0, 1'000.0, 1'500.0, 4),
        candidate(2'300.0, 2'300.0, 20.0, 3),
        candidate(-30.0, 1.0, 16.0, 0, true),
        candidate(-25.0, 5.0, 5.0, 100),
        candidate(274'877'906'048.0, 3.0, 2.0, 5),
        candidate(274'877'906'049.0, 4.0, 2.0, 4),
        candidate(500.0, 500.0, 4.0, -1)
    };
    auto board = candidates | std::views::transform([](Candidate& label) static { return Label_slot{.candidate = label, .list = {}}; }) | std::ranges::to<std::vector>();
    std::ranges::rotate(board, std::ranges::next(board.begin(), rotation));
    resolve_candidates(board, {}, {}, {.port = ON_4iRect{-10'000, -10'000, 10'000, 10'000}, .dpi = 1.0});
    CHECK_THAT(candidates | std::views::transform(&Candidate::verdict), Catch::Matchers::RangeEquals(expected));
}

TEST_CASE("Words stand on a plate drawn before them, and give way to one that hides their place or that they only drift over", "[rhino][display]") {
    constexpr double level = 10.0;
    const auto [plate, depth, left, expected] = GENERATE(table<std::uint32_t, double, double, Verdict>(
        {{0U, level, 0.0, Verdict::accepted}, {2U, level, 0.0, Verdict::refused}, {0U, 2.0 * level, 0.0, Verdict::refused}, {0U, level, 45.0, Verdict::refused}}));
    CAPTURE(plate, depth, left);
    Rows rows{};
    rows.facts.resize(3U);
    Candidate words{.anchor = {.box = ON_BoundingBox{ON_3dPoint{left, 0.0, 0.0}, ON_3dPoint{left + 20.0, 10.0, 0.0}}}, .root = ON_2dPoint{left + 10.0, 5.0}, .depth = depth, .part = 1U};
    std::array board{Label_slot{.candidate = words, .list = {}, .rows = rows}};
    const std::array panels{Panel_footprint{.box = ON_BoundingBox{ON_3dPoint{-50.0, -50.0, 0.0}, ON_3dPoint{50.0, 50.0, 0.0}}, .corners = {}, .list = {}, .depth = level, .part = plate}};
    resolve_candidates(board, {}, panels, {.port = ON_4iRect{-200, -200, 200, 200}, .dpi = 1.0});
    CHECK(words.verdict == expected);
}

}
