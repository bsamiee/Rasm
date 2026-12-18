#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/screens.hpp"

namespace rhino::interactive::scene {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Offscreen labels lose their place and equal priorities keep drawing order", "[unit][display]") {
    constexpr int edge = 10'000;
    const View view{.projection = {}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .port = ON_4iRect{-edge, -edge, edge, edge}, .dpi = 1.0};
    const auto candidate = [](double px, double py, double width, std::int32_t priority, bool stands = false) {
        return Candidate{.anchor = {.at = ON_2dPoint{px, py}, .box = ON_BoundingBox{ON_3dPoint{px, py, 0.0}, ON_3dPoint{px + width, py + width, 0.0}}}, .priority = priority, .stands = stands};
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
    constexpr auto accepted = Verdict::accepted;
    constexpr auto refused = Verdict::refused;
    auto [offset, expected] = GENERATE_COPY(table<std::size_t, std::array<Verdict, 12>>(
        {{0UZ, {accepted, refused, accepted, refused, accepted, accepted, refused, accepted, refused, refused, refused, accepted}},
            {1UZ, {refused, accepted, refused, refused, accepted, accepted, refused, accepted, refused, refused, refused, accepted}},
            {7UZ, {accepted, refused, accepted, refused, accepted, accepted, refused, accepted, refused, refused, refused, accepted}}}));
    CAPTURE(offset);
    std::ranges::rotate(candidates, std::ranges::next(candidates.begin(), static_cast<std::ptrdiff_t>(offset), candidates.end()));
    std::ranges::rotate(expected, std::ranges::next(expected.begin(), static_cast<std::ptrdiff_t>(offset), expected.end()));
    std::vector<std::reference_wrapper<Candidate>> board{candidates.begin(), candidates.end()};
    resolve_candidates(board, {}, view);
    CHECK_THAT(candidates | std::views::transform(&Candidate::verdict), Catch::Matchers::RangeEquals(expected));
}

}
