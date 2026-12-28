#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "geometry/meshes/atlas.h"
#include "geometry/meshes/drainage.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Water {
    std::vector<packed_float2> runoff;
    std::vector<float> arriving;
    std::vector<float> splash;

    auto row(std::size_t index, std::size_t width) const -> float {
        return std::ranges::fold_left(std::span{runoff}.subspan(index * width, width) | std::views::transform(&packed_float2::y), 0.0F, std::plus{}) / static_cast<float>(width);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rained(std::span<const Solid> solids, std::uint32_t side, const mesh_rain& rain) -> Water {
    const auto stage = required(staged(solids));
    const auto atlas = required(charted(*stage.shapes.front(), side, side)).atlas;
    const auto count = std::size_t{side} * side;
    Water water{.runoff = std::vector<packed_float2>(count), .arriving = std::vector<float>(count), .splash = std::vector<float>(count)};
    REQUIRE(mesh_drainage_measure(stage.scene.get(), 0U, atlas.get(), &rain, nullptr, nullptr, water.runoff.data(), water.arriving.data(), water.splash.data()) == mesh_status_done);
    return water;
}

auto roof() -> Solid {
    return sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = 2.0F * u, .y = 2.0F * v, .z = v + 1.0F}; });
}

auto wall() -> Solid {
    return sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = u, .y = 0.0F, .z = v}; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("water on a slope gathers the ground above it") {
    const auto water = rained(std::array{roof()}, 64U, {.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.0F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F, .seed = 1U});
    CHECK_THAT(water.row(31UZ, 64UZ), Catch::Matchers::WithinRel(1.0, 0.05));
    CHECK_THAT(water.row(60UZ, 64UZ), Catch::Matchers::WithinRel(2.0 * 60.5 / 64.0, 0.05));
    CHECK_THAT(water.arriving[32UZ * 64UZ + 32UZ], Catch::Matchers::WithinRel(0.8944, 0.05));
}

TEST_CASE("a wall takes the water of the roof that ends on it, across the seam between their charts") {
    const auto cover = sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = u, .y = 0.5F * v, .z = 1.0F + 0.5F * v}; });
    const mesh_rain rain{.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.005F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F, .seed = 1U};
    CHECK(rained(std::array{wall()}, 32U, rain).row(20UZ, 32UZ) < 0.05F);
    auto apart = wall() + cover;
    std::ranges::for_each(apart.coordinates | std::views::drop(6), [](packed_float2& place) { place.x += 4.0F; });
    CHECK_THAT(rained(std::array{apart}, 32U, rain).row(20UZ, 32UZ), Catch::Matchers::WithinRel(0.5, 0.1));
}

TEST_CASE("the foot of a wall takes splash and its head none") {
    const auto ground = box({.x = -2.0F, .y = -3.0F, .z = -1.0F}, {.x = 3.0F, .y = 3.0F, .z = 0.0F});
    const auto water =
        rained(std::array{wall(), ground}, 32U, {.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.005F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.4F, .rebound = 0.3F, .seed = 1U});
    const auto band = [&](std::size_t row) { return std::ranges::fold_left(std::span{water.splash}.subspan(row * 32UZ, 32UZ), 0.0F, std::plus{}) / 32.0F; };
    CHECK(band(31UZ) > 0.01F);
    CHECK(band(31UZ) > band(24UZ));
    CHECK(band(4UZ) == 0.0F);
}

}
