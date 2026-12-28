#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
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
    std::vector<float> unsheltered;
    std::vector<float> splash;

    auto row(std::size_t index, std::size_t width) const -> float {
        return std::ranges::fold_left(std::span{runoff}.subspan(index * width, width) | std::views::transform([](const auto& flow) static { return flow.y; }), 0.0F, std::plus{})
               / static_cast<float>(width);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drained(const mesh_scene& scene, const mesh_rain& rain, const mesh_drainage* _Nullable before = nullptr) -> std::unique_ptr<mesh_drainage, Release> {
    mesh_drainage* made{};
    REQUIRE(mesh_drainage_create(&scene, &rain, before, nullptr, nullptr, &made) == mesh_status_done);
    return std::unique_ptr<mesh_drainage, Release>{made};
}

auto water_on(const mesh_atlas& atlas, const mesh_drainage& drainage, std::uint32_t side) -> Water {
    const auto count = std::size_t{side} * side;
    const mesh_window whole{.x = 0U, .y = 0U, .width = side, .height = side};
    const auto places = charted(atlas, whole);
    Water water{.runoff = std::vector<packed_float2>(count), .arriving = std::vector<float>(count), .unsheltered = std::vector<float>(count), .splash = std::vector<float>(count)};
    REQUIRE(mesh_drainage_measure(&drainage, &places, 0.005F, nullptr, nullptr, water.runoff.data(), water.arriving.data(), water.unsheltered.data(), water.splash.data()) == mesh_status_done);
    return water;
}

auto rained(std::span<const Solid> solids, std::uint32_t side, const mesh_rain& rain) -> Water {
    const auto stage = required(staged(solids));
    return water_on(*required(charted(*stage.shapes.front(), side, side)).atlas, *drained(*stage.scene, rain), side);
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
    const auto water = rained(std::array{roof()}, 64U, {.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.01F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F});
    CHECK_THAT(water.row(31UZ, 64UZ), Catch::Matchers::WithinRel(1.0, 0.05));
    CHECK_THAT(water.row(60UZ, 64UZ), Catch::Matchers::WithinRel(2.0 * 60.5 / 64.0, 0.05));
    CHECK_THAT(water.arriving[32UZ * 64UZ + 32UZ], Catch::Matchers::WithinRel(0.8944, 0.05));
    CHECK_THAT(water.unsheltered[32UZ * 64UZ + 32UZ], Catch::Matchers::WithinRel(0.8944, 1.0e-3));
}

TEST_CASE("a wall takes the water of the roof that ends on it, across the seam between their charts") {
    const auto cover = sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = u, .y = 0.5F * v, .z = 1.0F + 0.5F * v}; });
    const mesh_rain rain{.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.005F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F};
    CHECK(rained(std::array{wall()}, 32U, rain).row(20UZ, 32UZ) < 0.05F);
    auto apart = wall() + cover;
    std::ranges::for_each(apart.coordinates | std::views::drop(6), [](packed_float2& place) { place.x += 4.0F; });
    CHECK_THAT(rained(std::array{apart}, 32U, rain).row(20UZ, 32UZ), Catch::Matchers::WithinRel(0.5, 0.1));
}

TEST_CASE("splash reaches the foot of a wall and nothing past its rebound") {
    const auto ground = box({.x = -2.0F, .y = -3.0F, .z = -1.0F}, {.x = 3.0F, .y = 3.0F, .z = 0.0F});
    const auto water = rained(std::array{wall(), ground}, 32U, {.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.005F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.4F, .rebound = 0.3F});
    const auto band = [&](std::size_t row) { return std::ranges::fold_left(std::span{water.splash}.subspan(row * 32UZ, 32UZ), 0.0F, std::plus{}) / 32.0F; };
    CHECK(band(31UZ) > 0.01F);
    CHECK(band(4UZ) == 0.0F);
}

TEST_CASE("a moved sill keeps driven rain off another stretch of wall, and carrying the first drainage over changes nothing") {
    constexpr std::uint32_t side = 128U;
    const auto face = sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = 2.0F * u, .y = 0.0F, .z = 2.0F * v}; });
    const auto sill = [](float left) static { return box({.x = left, .y = -0.2F, .z = 1.5F}, {.x = left + 0.6F, .y = 0.0F, .z = 1.55F}); };
    const mesh_rain rain{.up = {.z = 1.0F}, .fall = {.y = 0.5F, .z = -1.0F}, .gusts = 0.0F, .spacing = 0.01F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F};
    const auto before = required(staged(std::array{face, sill(0.2F)}));
    const auto after = required(staged(std::array{face, sill(1.2F)}));
    const auto atlas = required(charted(*before.shapes.front(), side, side)).atlas;
    const auto first = drained(*before.scene, rain);
    const auto water = water_on(*atlas, *drained(*after.scene, rain), side);
    const auto carried = water_on(*atlas, *drained(*after.scene, rain, first.get()), side);
    CHECK(std::ranges::max(std::views::zip_transform([](float a, float b) static { return std::abs(a - b); }, water.arriving, carried.arriving)) < 1.0e-4F);
    constexpr auto under = 40UZ * side;
    CHECK(water.arriving[under + 96UZ] < 0.05F);
    CHECK_THAT(water.unsheltered[under + 96UZ], Catch::Matchers::WithinRel(0.5, 0.02));
    CHECK_THAT(water.arriving[under + 32UZ], Catch::Matchers::WithinRel(0.5, 0.02));
    CHECK(water_on(*atlas, *first, side).arriving[under + 32UZ] < 0.05F);
}

}
