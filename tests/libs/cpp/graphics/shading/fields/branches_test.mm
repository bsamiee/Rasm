#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <vector>

#include "graphics/shading/fields/branches.h"

namespace shading {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Bends lie between the stations of a fork, on its sheet, and are measured along their own way", "[fields]") {
    const auto depth = GENERATE(0U, 1U, 5U);
    CAPTURE(depth);
    const std::array given{
        field_branch_station{.position = {.x = 0, .y = 0, .z = 0}, .radius = 0.4F},
        field_branch_station{.position = {.x = 0, .y = 8, .z = 0}, .radius = 0.2F, .arrival = 8, .parent = 1},
        field_branch_station{.position = {.x = 6, .y = 8, .z = 0}, .radius = 0.2F, .arrival = 14, .parent = 2},
        field_branch_station{.position = {.x = 0, .y = 11, .z = 0}, .radius = 0, .arrival = 11, .parent = 2, .order = 1}
    };
    const field_branch_bends bends{.displacement = 0.3F, .roughness = 0.6F, .depth = depth, .drift = 0, .facing = {.x = 0, .y = 0, .z = 1}, .seed = {.seed = 7, .draw = 0, .stream = 0}};
    std::vector<field_branch_station> bent(field_branches_bend(given.data(), given.size(), &bends, nullptr, 0));
    const auto pieces = std::size_t{1} << depth;
    REQUIRE(bent.size() == 1 + (3 * pieces));
    REQUIRE(field_branches_bend(given.data(), given.size(), &bends, bent.data(), bent.size()) == bent.size());

    std::ranges::for_each(std::views::indices(given.size()), [&](std::size_t row) {
        const auto& kept = bent[row * pieces];
        CAPTURE(row);
        CHECK((kept.position.x == given[row].position.x && kept.position.y == given[row].position.y));
        CHECK_THAT(kept.radius, WithinAbs(given[row].radius, 1e-6));
        CHECK(kept.order == given[row].order);
    });
    CHECK(bent[1 + (2 * pieces)].parent == 1 + pieces);
    std::ranges::for_each(std::views::indices(bent.size()) | std::views::drop(1), [&](std::size_t row) {
        const auto& to = bent[row];
        CAPTURE(row);
        REQUIRE((to.parent > 0U && to.parent <= row));
        const auto& from = bent[to.parent - 1U];
        CHECK(to.position.z == 0.0F);
        CHECK_THAT(double(to.distance) - double(from.distance), WithinRel(std::hypot(double(to.position.x) - from.position.x, double(to.position.y) - from.position.y), 1e-3));
    });
}

}
