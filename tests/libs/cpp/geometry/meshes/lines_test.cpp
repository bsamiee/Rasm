#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "geometry/meshes/atlas.h"
#include "geometry/meshes/lines.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Reading {
    float distance;
    float height;
    float along;
    float side;
    float pressure;
    std::uint32_t line;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lines_on(const mesh_scene& scene, mesh_edge_kind kind, float gap = 0.0F) -> std::unique_ptr<mesh_lines, Release> {
    const mesh_edge_search search{.body = 0U, .kind = kind, .crease = 0.2F, .gap = gap};
    mesh_lines* found{};
    REQUIRE(mesh_lines_find(&scene, &search, nullptr, nullptr, &found) == mesh_status_done);
    return std::unique_ptr<mesh_lines, Release>{found};
}

auto reading_at(const mesh_lines& lines, const mesh_scene& scene, packed_float3 point, float reach = 10.0F) -> Reading {
    const auto site = site_near(scene, point);
    const auto places = listed(scene, std::span{&site, 1UZ});
    float distance{};
    float height{};
    packed_float4 stroke{};
    std::uint32_t line{};
    REQUIRE(mesh_lines_measure(&lines, &places, reach, {.z = 1.0F}, nullptr, nullptr, &distance, &height, &stroke, &line) == mesh_status_done);
    return {.distance = distance, .height = height, .along = stroke.x, .side = stroke.y, .pressure = stroke.w, .line = line};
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

TEST_CASE("the joint of two stacked bricks is no inner corner of their face") {
    const auto bricks = box({}, {.x = 1.0F, .y = 1.0F, .z = 1.0F}) + box({.z = 1.0F}, {.x = 1.0F, .y = 1.0F, .z = 2.0F});
    const auto stage = required(staged(std::array{bricks}));
    const auto corners = lines_on(*stage.scene, mesh_edge_kind_concave);
    CHECK(reading_at(*corners, *stage.scene, {.x = 0.5F, .y = 0.0F, .z = 0.95F}).line == none);
    const auto rims = lines_on(*stage.scene, mesh_edge_kind_boundary);
    const mesh_segment* segments{};
    CHECK(mesh_lines_segments_read(rims.get(), &segments) == 0UZ);
}

TEST_CASE("an atlas reads under each texel what its site reads") {
    constexpr std::uint32_t side = 200U;
    const auto wave = sheet(24U, 24U, [](float u, float v) { return packed_float3{.x = 2.0F * u, .y = 0.1F * std::sin(9.0F * u), .z = 2.0F * v}; });
    const auto stage = required(staged(std::array{wave}));
    const auto atlas = required(charted(*stage.shapes.front(), side, side)).atlas;
    const auto points = std::views::indices(40UZ) | std::views::transform([](std::size_t index) {
        const auto turn = 0.6F * static_cast<float>(index);
        return mesh_line_point{.place = {.x = 1.0F + 0.02F * turn * std::cos(turn), .y = 0.0F, .z = 1.0F + 0.02F * turn * std::sin(turn)}, .width = 0.03F, .pressure = 1.0F};
    }) | std::ranges::to<std::vector>();
    const mesh_line spiral{.points = points.data(), .count = points.size(), .closed = 0U, .reserved = 0U};
    mesh_lines* made{};
    REQUIRE(mesh_lines_create(&spiral, 1UZ, &made) == mesh_status_done);
    const std::unique_ptr<mesh_lines, Release> drawn{made};
    const mesh_window whole{.x = 0U, .y = 0U, .width = side, .height = side};
    std::vector<mesh_site> sites(std::size_t{side} * side);
    REQUIRE(mesh_atlas_sites_read(atlas.get(), &whole, 0U, nullptr, nullptr, sites.data(), nullptr) == mesh_status_done);
    const auto distances = [&](const mesh_places& places) {
        std::vector<float> found(sites.size());
        REQUIRE(mesh_lines_measure(drawn.get(), &places, 0.4F, {.z = 1.0F}, nullptr, nullptr, found.data(), nullptr, nullptr, nullptr) == mesh_status_done);
        return found;
    };
    const auto apart = distances(listed(*stage.scene, sites));
    const auto joined = distances(charted(*atlas, whole, stage.scene.get()));
    CHECK(std::ranges::all_of(std::views::zip(apart, joined), [](const auto& pair) static { return std::abs(std::get<0>(pair) - std::get<1>(pair)) <= 1.0e-6F * std::abs(std::get<0>(pair)); }));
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
