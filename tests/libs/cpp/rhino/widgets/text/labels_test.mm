#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/text/labels.hxx"
#include "rhino_host/top_view.hxx"
#include "testing/string_makers.hxx"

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

TEST_CASE("Words stand on a tilted plate drawn before them, and give way to one that hides their place or that they only drift over", "[rhino][display]") {
    constexpr double middle = 200.0;
    constexpr test::Top_view top{.port = {400, 400}, .pixels_per_unit = 1.0, .eye = 200.0, .depth = {1.0, 400.0}};
    const auto [plate, left, behind, expected] = GENERATE(table<std::uint32_t, double, double, Verdict>(
        {{0U, 230.0, 0.0, Verdict::accepted}, {2U, 230.0, 0.0, Verdict::refused}, {0U, 230.0, 5.0, Verdict::refused}, {0U, 245.0, 0.0, Verdict::refused}}));
    CAPTURE(plate, left, behind);
    const View view{.viewport = top.projection(), .port = ON_4iRect{0, 0, 400, 400}, .dpi = 1.0};
    REQUIRE(view.viewport.has_value());
    Rows rows{};
    rows.facts.resize(3U);
    const double across = left + 10.0;
    Candidate words{
        .anchor = {.box = ON_BoundingBox{ON_3dPoint{left, middle, 0.0}, ON_3dPoint{left + 20.0, middle + 10.0, 0.0}}},
        .root = ON_3dPoint{across, middle + 5.0, top.eye + (across - middle) + behind},
        .part = 1U
    };
    std::array board{Label_slot{.candidate = words, .list = {}, .rows = rows}};
    const std::array panels{Panel_footprint{
        .box = ON_BoundingBox{ON_3dPoint{middle - 50.0, middle - 50.0, 0.0}, ON_3dPoint{middle + 50.0, middle + 50.0, 0.0}},
        .corners = {},
        .list = {},
        .part = plate,
        .plane = ON_Plane{ON_3dPoint::Origin, ON_3dVector{1.0, 0.0, -1.0}, ON_3dVector::YAxis},
        .farthest = top.eye + 50.0
    }};
    resolve_candidates(board, {}, panels, view);
    CHECK(words.verdict == expected);
}

}
