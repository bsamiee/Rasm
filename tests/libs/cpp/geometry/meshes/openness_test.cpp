#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <numbers>

#include "geometry/meshes/openness.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a sill keeps upright rain off the wall below it and leaves the wall beside it open") {
    const auto wall = box({}, {.x = 2.0F, .y = 0.2F, .z = 3.0F});
    const auto sill = box({.x = 0.5F, .y = -0.1F, .z = 2.0F}, {.x = 1.5F, .y = 0.0F, .z = 2.05F});
    const auto stage = required(staged(std::array{wall, sill}));
    const mesh_openness rain{.toward = {.z = 1.0F}, .spread = 0.02F, .reach = 0.0F, .samples = 64U, .space = mesh_space_scene};
    const std::array sites{site_near(*stage.scene, {.x = 1.0F, .y = 0.0F, .z = 1.5F}), site_near(*stage.scene, {.x = 0.2F, .y = 0.0F, .z = 1.5F})};
    std::array<packed_float4, 2> open{};
    REQUIRE(mesh_openness_measure(stage.scene.get(), sites.data(), sites.size(), &rain, open.data(), nullptr) == mesh_status_done);
    CHECK(open[0].w < 0.01F);
    CHECK(open[1].w > 0.99F);
}

TEST_CASE("half the sky is open beside an endless wall") {
    const auto ground = box({.x = -50.0F, .y = -50.0F, .z = -1.0F}, {.x = 50.0F, .y = 50.0F, .z = 0.0F});
    const auto wall = box({.x = 0.0F, .y = -50.0F, .z = 0.0F}, {.x = 1.0F, .y = 50.0F, .z = 400.0F});
    const auto stage = required(staged(std::array{ground, wall}));
    const mesh_openness sky{.toward = {}, .spread = 0.5F * std::numbers::pi_v<float>, .reach = 0.0F, .samples = 4096U, .space = mesh_space_scene};
    const auto site = site_near(*stage.scene, {.x = -0.01F, .y = 0.0F, .z = 0.0F});
    packed_float4 open{};
    REQUIRE(mesh_openness_measure(stage.scene.get(), &site, 1UZ, &sky, &open, nullptr) == mesh_status_done);
    CHECK_THAT(open.w, Catch::Matchers::WithinAbs(0.5, 0.02));
    CHECK(open.x < -0.3F);
}

TEST_CASE("a plate gives its own thickness at any spread, and an open sheet none") {
    const float spread = GENERATE(0.0F, 0.6F, 1.2F);
    CAPTURE(spread);
    const auto plate = box({.x = -10.0F, .y = -10.0F, .z = 0.0F}, {.x = 10.0F, .y = 10.0F, .z = 0.04F});
    const auto open = sheet(1U, 1U, [](float u, float v) { return packed_float3{.x = u + 100.0F, .y = v, .z = 0.0F}; });
    const auto stage = required(staged(std::array{plate, open}));
    const std::array sites{site_near(*stage.scene, {.z = 0.04F}), site_near(*stage.scene, {.x = 100.5F, .y = 0.5F}, 1U)};
    const mesh_thickness asked{.spread = spread, .reach = 0.0F, .samples = 32U};
    std::array<float, 2> depths{};
    std::array<mesh_site, 2> ends{};
    REQUIRE(mesh_thickness_measure(stage.scene.get(), sites.data(), sites.size(), &asked, depths.data(), ends.data()) == mesh_status_done);
    CHECK_THAT(depths[0], Catch::Matchers::WithinRel(0.04, 0.001));
    CHECK(depths[1] == 0.0F);
    CHECK(ends[1].body == none);
    packed_float4 across{};
    REQUIRE(mesh_sites_read(stage.scene.get(), ends.data(), 1UZ, mesh_space_scene, &across, nullptr, nullptr) == mesh_status_done);
    CHECK_THAT(across.z, Catch::Matchers::WithinAbs(0.0, 1.0e-5));
}

}
