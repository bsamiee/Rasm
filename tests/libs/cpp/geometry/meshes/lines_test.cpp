#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>
#include <limits>
#include <memory>
#include <vector>

#include "geometry/meshes/lines.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lines_on(const mesh_scene& scene, mesh_edge_kind kind, float gap = 0.0F) -> std::unique_ptr<mesh_lines, Release> {
    const mesh_edge_search search{.body = 0U, .kind = kind, .crease = 0.2F, .gap = gap};
    mesh_lines* found{};
    REQUIRE(mesh_lines_find(&scene, &search, nullptr, nullptr, &found) == mesh_status_done);
    return std::unique_ptr<mesh_lines, Release>{found};
}

auto reading_at(const mesh_lines& lines, const mesh_scene& scene, packed_float3 point, float reach = 10.0F) -> mesh_line_reading {
    const auto site = site_near(scene, point);
    mesh_line_reading reading{};
    REQUIRE(mesh_lines_measure(&lines, &scene, &site, 1UZ, reach, {.z = 1.0F}, &reading) == mesh_status_done);
    return reading;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a wall measures its height above the ground it stands on or is sunk into") {
    const float sunk = GENERATE(0.0F, 0.3F);
    CAPTURE(sunk);
    const auto wall = box({.x = 0.0F, .y = 0.0F, .z = -sunk}, {.x = 2.0F, .y = 0.2F, .z = 3.0F});
    const auto ground = box({.x = -5.0F, .y = -5.0F, .z = -1.0F}, {.x = 5.0F, .y = 5.0F, .z = 0.0F});
    const auto stage = required(staged(std::array{wall, ground}));
    const auto& scene = *stage.scene;
    const auto contact = lines_on(scene, mesh_edge_kind_contact, 0.001F);
    const auto reading = reading_at(*contact, scene, {.x = 1.0F, .y = 0.0F, .z = 0.7F});
    CHECK_THAT(reading.height, Catch::Matchers::WithinAbs(0.7, 0.002));
    CHECK_THAT(reading.distance, Catch::Matchers::WithinAbs(0.7, 0.002));
    CHECK(reading.line == 1U);
    const auto beyond = reading_at(*contact, scene, {.x = 1.0F, .y = 0.0F, .z = 0.7F}, 0.1F);
    CHECK(beyond.line == none);
    CHECK(beyond.height >= std::numeric_limits<float>::max());
}

TEST_CASE("an edge on the far side of a thin plate is passed over") {
    const auto step = box({.x = -1.0F, .y = -1.0F, .z = 0.0F}, {.x = 1.0F, .y = 1.0F, .z = 0.01F});
    const auto stage = required(staged(std::array{step}));
    const auto& scene = *stage.scene;
    const auto arrises = lines_on(scene, mesh_edge_kind_convex);
    const mesh_segment* segments{};
    CHECK(mesh_lines_segments_read(arrises.get(), &segments) == 12UZ);
    const auto reading = reading_at(*arrises, scene, {.x = 0.6F, .y = 0.0F, .z = 0.01F});
    CHECK_THAT(reading.distance, Catch::Matchers::WithinAbs(0.4, 1.0e-4));
    CHECK_THAT(reading.height, Catch::Matchers::WithinAbs(0.0, 1.0e-5));
}

TEST_CASE("the wider of two strokes covers a place nearer the middle of the thin one") {
    const auto floor = box({.x = -1.0F, .y = -1.0F, .z = -1.0F}, {.x = 1.0F, .y = 1.0F, .z = 0.0F});
    const auto stage = required(staged(std::array{floor}));
    const auto& scene = *stage.scene;
    const std::vector<mesh_line_point> thin{{.place = {.x = -1.0F, .y = 0.1F}, .width = 0.0F, .pressure = 1.0F}, {.place = {.x = 1.0F, .y = 0.1F}, .width = 0.0F, .pressure = 1.0F}};
    const std::vector<mesh_line_point> wide{{.place = {.x = -1.0F, .y = -0.2F}, .width = 0.6F, .pressure = 0.0F}, {.place = {.x = 1.0F, .y = -0.2F}, .width = 0.6F, .pressure = 1.0F}};
    const std::array lines{mesh_line{.points = thin.data(), .count = thin.size(), .closed = 0U, .reserved = 0U}, mesh_line{.points = wide.data(), .count = wide.size(), .closed = 0U, .reserved = 0U}};
    mesh_lines* made{};
    REQUIRE(mesh_lines_create(lines.data(), lines.size(), &made) == mesh_status_done);
    const std::unique_ptr<mesh_lines, Release> drawn{made};
    const auto reading = reading_at(*drawn, scene, {.x = 0.0F, .y = 0.0F, .z = 0.0F});
    CHECK(reading.line == 1U);
    CHECK_THAT(reading.along, Catch::Matchers::WithinAbs(1.0, 1.0e-4));
    CHECK_THAT(reading.pressure, Catch::Matchers::WithinAbs(0.5, 1.0e-4));
    CHECK(reading.side == 1.0F);
}

}
