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
#include "rhino/widgets/text/labels.hpp"
#include "testing/string_makers.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Labels take their place standing first, then by priority, then as drawn, and one cut by the view takes none", "[rhino][display]") {
    constexpr auto accepted = Verdict::accepted;
    constexpr auto refused = Verdict::refused;
    const auto [rotation, expected] = GENERATE(table<std::ptrdiff_t, std::array<Verdict, 9>>(
        {{0, {accepted, refused, accepted, refused, accepted, accepted, refused, refused, accepted}}, {1, {refused, accepted, refused, refused, accepted, accepted, refused, refused, accepted}}}));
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
        candidate(-30.0, 1.0, 16.0, 0, true),
        candidate(-25.0, 5.0, 5.0, 100),
        candidate(199.0, 3.0, 2.0, 5),
        candidate(197.0, 4.0, 2.5, 4)
    };
    auto board = candidates | std::views::transform([](Candidate& label) static { return Label_slot{.candidate = label, .list = {}}; }) | std::ranges::to<std::vector>();
    std::ranges::rotate(board, std::ranges::next(board.begin(), rotation));
    resolve_candidates(board, {}, {}, {.port = ON_4iRect{-200, -200, 200, 200}, .dpi = 1.0});
    CHECK_THAT(candidates | std::views::transform(&Candidate::verdict), Catch::Matchers::RangeEquals(expected));
}

}
