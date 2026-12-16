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

#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/screens.hpp"

namespace rhino::interactive::scene {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Offscreen labels lose their place and equal priorities keep drawing order", "[unit][display]") {
    constexpr int edge = 10'000;
    const View view{.projection = {}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .port = ON_4iRect{-edge, -edge, edge, edge}, .dpi = 1.0};
    const ON_BoundingBox screen{ON_3dPoint{-edge, -edge, 0.0}, ON_3dPoint{edge, edge, 0.0}};
    const auto candidate = [](double px, double py, double width, std::int32_t priority, bool stands = false) {
        return Candidate{.anchor = {.at = ON_2dPoint{px, py}, .box = ON_BoundingBox{ON_3dPoint{px, py, 0.0}, ON_3dPoint{px + width, py + width, 0.0}}}, .priority = priority, .stands = stands};
    };
    std::array original{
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
    const auto offset = GENERATE(0UZ, 1UZ, 7UZ);
    CAPTURE(offset);
    std::ranges::rotate(original, std::ranges::next(original.begin(), static_cast<std::ptrdiff_t>(offset), original.end()));
    auto expected = original;
    std::ranges::for_each(expected, [](Candidate& held) static { held.verdict = held.stands ? Verdict::accepted : Verdict::pending; });
    auto ordered = std::views::indices(expected.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(ordered, std::ranges::greater{}, [&expected](std::size_t index) { return expected[index].priority; });
    std::ranges::for_each(ordered, [&expected, &screen](std::size_t index) {
        Candidate& current = expected[index];
        const bool overlaps = std::ranges::any_of(expected, [&current](const Candidate& other) { return other.verdict == Verdict::accepted && !other.anchor.box.IsDisjoint(current.anchor.box); });
        const bool placeable = screen.Includes(current.anchor.box) && !overlaps;
        current.verdict = current.verdict != Verdict::pending ? current.verdict : placeable ? Verdict::accepted : Verdict::refused;
    });
    auto actual = original;
    std::vector<std::reference_wrapper<Candidate>> board{actual.begin(), actual.end()};
    resolve_candidates(board, {}, view);
    CHECK_THAT(actual | std::views::transform(&Candidate::verdict), Catch::Matchers::RangeEquals(expected | std::views::transform(&Candidate::verdict)));
}

}
