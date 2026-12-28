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

#include "geometry/meshes/atlas.h"
#include "geometry/meshes/openness.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("half the sky is open beside an endless wall") {
    const auto ground = box({.x = -50.0F, .y = -50.0F, .z = -1.0F}, {.x = 50.0F, .y = 50.0F, .z = 0.0F});
    const auto wall = box({.x = 0.0F, .y = -50.0F, .z = 0.0F}, {.x = 1.0F, .y = 50.0F, .z = 400.0F});
    const auto stage = required(staged(std::array{ground, wall}));
    const mesh_openness sky{.toward = {}, .spread = 0.5F * std::numbers::pi_v<float>, .reach = 0.0F, .error = 0.005F, .space = mesh_space_scene};
    const auto site = site_near(*stage.scene, {.x = -0.01F, .y = 0.0F, .z = 0.0F});
    packed_float4 open{};
    const auto places = listed(*stage.scene, std::span{&site, 1UZ});
    REQUIRE(mesh_openness_measure(&places, &sky, nullptr, nullptr, &open, nullptr) == mesh_status_done);
    CHECK_THAT(float{open.w}, Catch::Matchers::WithinAbs(0.5, 0.02));
    CHECK(open.x < -0.3F);
}

TEST_CASE("a moved sill changes the wall in the windows it reaches alone") {
    constexpr std::uint32_t side = 1024U;
    const auto wall = sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = 4.0F * u, .y = 0.0F, .z = 4.0F * v}; });
    const auto sill = [](float height) static { return box({.x = 1.5F, .y = -0.1F, .z = height}, {.x = 2.5F, .y = 0.0F, .z = height + 0.05F}); };
    const auto before = required(staged(std::array{wall, sill(2.0F)}));
    const auto after = required(staged(std::array{wall, sill(2.2F)}));
    const auto atlas = required(charted(*before.shapes.front(), side, side)).atlas;
    const mesh_openness sky{.toward = {.z = 1.0F}, .spread = 0.5F * std::numbers::pi_v<float>, .reach = 0.0F, .error = 0.02F, .space = mesh_space_raster};
    const auto measured = [&](const mesh_scene& scene, const mesh_window& window) {
        std::vector<float> received(std::size_t{window.width} * window.height);
        const auto places = charted(*atlas, window, &scene, 0.05F);
        REQUIRE(mesh_openness_measure(&places, &sky, nullptr, nullptr, nullptr, received.data()) == mesh_status_done);
        return received;
    };
    const mesh_window whole{.x = 0U, .y = 0U, .width = side, .height = side};
    auto patched = measured(*before.scene, whole);
    const auto fresh = measured(*after.scene, whole);
    std::vector<mesh_window> windows(64UZ);
    std::size_t count{};
    REQUIRE(mesh_openness_changes_find(atlas.get(), before.scene.get(), after.scene.get(), 0U, &sky, nullptr, nullptr, windows.data(), windows.size(), &count) == mesh_status_done);
    REQUIRE(count <= windows.size());
    windows.resize(count);
    CHECK(std::ranges::fold_left(windows, 0U, [](std::uint32_t area, const mesh_window& window) static { return area + window.width * window.height; }) < side * side / 8U * 5U);
    std::ranges::for_each(windows, [&](const mesh_window& window) {
        const auto again = measured(*after.scene, window);
        std::ranges::for_each(std::views::indices(again.size()), [&](std::size_t index) { patched[(window.y + index / window.width) * side + window.x + index % window.width] = again[index]; });
    });
    CHECK(std::ranges::max(std::views::zip_transform([](float a, float b) static { return std::abs(a - b); }, patched, fresh)) < 0.03F);
    CHECK_THAT(fresh[476UZ * side + 40UZ], Catch::Matchers::WithinAbs(0.5, 0.03));
}

TEST_CASE("a part set into a wall leaves the wall its own thickness") {
    const auto wall = box({.x = -2.0F, .y = 0.0F, .z = -2.0F}, {.x = 2.0F, .y = 0.3F, .z = 2.0F}) + box({.x = -0.5F, .y = 0.1F, .z = -0.5F}, {.x = 0.5F, .y = 0.2F, .z = 0.5F});
    const auto stage = required(staged(std::array{wall}));
    const auto site = site_near(*stage.scene, {.x = 0.0F, .y = 0.0F, .z = 0.0F});
    const mesh_thickness asked{.spread = 0.0F, .reach = 0.0F, .error = 0.05F};
    float depth{};
    const auto places = listed(*stage.scene, std::span{&site, 1UZ});
    REQUIRE(mesh_thickness_measure(&places, &asked, nullptr, nullptr, &depth, nullptr) == mesh_status_done);
    CHECK_THAT(depth, Catch::Matchers::WithinRel(0.2, 0.01));
}

TEST_CASE("a plate gives its own thickness at any spread, and an open sheet none") {
    const float spread = GENERATE(0.0F, 0.6F, 1.2F);
    CAPTURE(spread);
    const auto plate = box({.x = -10.0F, .y = -10.0F, .z = 0.0F}, {.x = 10.0F, .y = 10.0F, .z = 0.04F});
    const auto open = sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = u + 100.0F, .y = v, .z = 0.0F}; });
    const auto stage = required(staged(std::array{plate, open}));
    const std::array sites{site_near(*stage.scene, {.z = 0.04F}), site_near(*stage.scene, {.x = 100.5F, .y = 0.5F}, 1U)};
    const mesh_thickness asked{.spread = spread, .reach = 0.0F, .error = 0.05F};
    std::array<float, 2> depths{};
    std::array<mesh_site, 2> ends{};
    const auto places = listed(*stage.scene, sites);
    REQUIRE(mesh_thickness_measure(&places, &asked, nullptr, nullptr, depths.data(), ends.data()) == mesh_status_done);
    CHECK_THAT(depths[0], Catch::Matchers::WithinRel(0.04, 0.001));
    CHECK(depths[1] == 0.0F);
    CHECK(ends[1].body == none);
    packed_float4 across{};
    const auto exits = listed(*stage.scene, std::span{ends}.first(1UZ));
    REQUIRE(mesh_sites_read(&exits, mesh_space_scene, {}, nullptr, nullptr, &across, nullptr, nullptr, nullptr, nullptr) == mesh_status_done);
    CHECK_THAT(float{across.z}, Catch::Matchers::WithinAbs(0.0, 1.0e-5));
}

}
