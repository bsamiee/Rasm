#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "geometry/meshes/atlas.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto cut_strip() -> Solid {
    return {
        .positions = {{}, {.x = 1.0F}, {.x = 1.0F, .y = 1.0F}, {.y = 1.0F}, {.x = 2.0F}, {.x = 2.0F, .y = 1.0F}},
        .triangles = {0U, 1U, 2U, 0U, 2U, 3U, 1U, 4U, 5U, 1U, 5U, 2U},
        .normals = {},
        .coordinates =
            {packed_float2{0.0625F, 0.25F},
                packed_float2{0.3125F, 0.25F},
                packed_float2{0.3125F, 0.5F},
                packed_float2{0.0625F, 0.25F},
                packed_float2{0.3125F, 0.5F},
                packed_float2{0.0625F, 0.5F},
                packed_float2{0.875F, 0.25F},
                packed_float2{0.875F, 0.5F},
                packed_float2{0.625F, 0.5F},
                packed_float2{0.875F, 0.25F},
                packed_float2{0.625F, 0.5F},
                packed_float2{0.625F, 0.25F}},
        .frame = {}
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("windows of an atlas join into the whole, and coverage sums to the area of its charts") {
    const auto stage = required(staged(std::array{cut_strip()}));
    const auto [atlas, pitch] = required(charted(*stage.shapes.front(), 50U, 50U));
    CHECK_THAT(pitch, Catch::Matchers::WithinRel(0.08, 1.0e-4));
    std::vector<mesh_site> whole(2500UZ);
    std::vector<std::uint32_t> charts(2500UZ);
    const mesh_window all{.x = 0U, .y = 0U, .width = 50U, .height = 50U};
    REQUIRE(mesh_atlas_sites_read(atlas.get(), &all, 3U, nullptr, nullptr, whole.data(), charts.data()) == mesh_status_done);
    const auto covered = std::ranges::fold_left(whole | std::views::transform(&mesh_site::coverage), 0.0F, std::plus{});
    CHECK_THAT(covered, Catch::Matchers::WithinRel(2.0 * 12.5 * 12.5, 1.0e-4));
    CHECK(std::ranges::max(charts) == 2U);
    std::vector<mesh_site> part(7UZ * 11UZ);
    const mesh_window window{.x = 10U, .y = 27U, .width = 7U, .height = 11U};
    REQUIRE(mesh_atlas_sites_read(atlas.get(), &window, 3U, nullptr, nullptr, part.data(), nullptr) == mesh_status_done);
    CHECK(std::ranges::all_of(std::views::indices(part.size()), [&](std::size_t index) {
        const auto& same = whole[(27UZ + index / 7UZ) * 50UZ + 10UZ + index % 7UZ];
        return part[index].body == same.body && part[index].triangle == same.triangle && std::abs(part[index].coverage - same.coverage) <= 0.0F;
    }));
}

TEST_CASE("a half folded back over its seam is a chart of its own, and its number says that it lies mirrored") {
    auto folded = cut_strip();
    folded.coordinates = {
        packed_float2{0.25F, 0.25F},
        packed_float2{0.5F, 0.25F},
        packed_float2{0.5F, 0.5F},
        packed_float2{0.25F, 0.25F},
        packed_float2{0.5F, 0.5F},
        packed_float2{0.25F, 0.5F},
        packed_float2{0.5F, 0.25F},
        packed_float2{0.0F, 0.25F},
        packed_float2{0.0F, 0.5F},
        packed_float2{0.5F, 0.25F},
        packed_float2{0.0F, 0.5F},
        packed_float2{0.5F, 0.5F}
    };
    const auto stage = required(staged(std::array{folded}));
    const auto atlas = required(charted(*stage.shapes.front(), 64U, 64U)).atlas;
    const mesh_window row{.x = 0U, .y = 40U, .width = 64U, .height = 1U};
    std::vector<mesh_site> sites(64UZ);
    std::vector<std::uint32_t> charts(64UZ);
    REQUIRE(mesh_atlas_sites_read(atlas.get(), &row, 0U, nullptr, nullptr, sites.data(), charts.data()) == mesh_status_done);
    CHECK(charts[24] == 1U);
    CHECK(charts[8] == 0x8000'0002U);
}

TEST_CASE("a texel past the border goes on in the turned chart, in this tile paired both ways and in the next one counted from here") {
    const auto tile = GENERATE(0U, 1U);
    CAPTURE(tile);
    auto strip = cut_strip();
    std::ranges::for_each(strip.coordinates | std::views::drop(6), [&](packed_float2& place) { place.x += static_cast<float>(tile); });
    const auto stage = required(staged(std::array{strip}));
    std::array<packed_float2, 4> tiles{};
    std::size_t covered{};
    REQUIRE(mesh_shape_tiles_read(stage.shapes.front().get(), none, tiles.data(), tiles.size(), &covered) == mesh_status_done);
    CHECK(covered == 1UZ + tile);
    CHECK_THAT(float{tiles[tile].x}, Catch::Matchers::WithinAbs(tile, 0.0));

    const auto atlas = required(charted(*stage.shapes.front(), 64U, 64U, 3U)).atlas;
    const mesh_window all{.x = 0U, .y = 0U, .width = 64U, .height = 64U};
    std::vector<mesh_continuation> found(4096UZ);
    std::vector<std::uint32_t> mutual(4096UZ);
    std::size_t count{};
    REQUIRE(mesh_atlas_continue(atlas.get(), &all, nullptr, nullptr, found.data(), mutual.data(), found.size(), &count) == mesh_status_done);
    const auto rows = std::span{found}.first(count);
    const auto at = [&](std::uint32_t column, std::uint32_t row) { return std::ranges::find_if(rows, [&](const mesh_continuation& held) { return held.column == column && held.row == row; }); };
    const auto next = at(20U, 40U);
    REQUIRE(next != rows.end());
    CHECK_THAT(float{next->texel.x}, Catch::Matchers::WithinAbs(48.5 + 64.0 * tile, 0.01));
    CHECK_THAT(float{next->texel.y}, Catch::Matchers::WithinAbs(47.5, 0.01));
    CHECK_THAT(float{next->right.y}, Catch::Matchers::WithinAbs(-1.0, 1.0e-3));
    CHECK_THAT(float{next->down.x}, Catch::Matchers::WithinAbs(1.0, 1.0e-3));
    constexpr auto left = 1U << 3U;
    CHECK(((mutual[static_cast<std::size_t>(std::ranges::distance(rows.begin(), next))] & left) != 0U) == (tile == 0U));
    CHECK(at(30U, 40U) == rows.end());

    std::vector<mesh_site> sites(4096UZ);
    std::vector<std::uint32_t> charts(4096UZ);
    REQUIRE(mesh_atlas_sites_read(atlas.get(), &all, 0U, nullptr, nullptr, sites.data(), charts.data()) == mesh_status_done);
    CHECK(charts[40UZ * 64UZ + 20UZ] == 1U);
    CHECK(charts[40UZ * 64UZ + 30UZ] == 0U);
    packed_float4 place{};
    packed_float4 tangent{};
    const auto places = charted(*atlas, {.x = 20U, .y = 40U, .width = 1U, .height = 1U});
    REQUIRE(mesh_sites_read(&places, mesh_space_scene, {}, nullptr, nullptr, &place, nullptr, &tangent, nullptr, nullptr) == mesh_status_done);
    CHECK_THAT(float{place.x}, Catch::Matchers::WithinAbs(1.03125, 1.0e-4));
    CHECK_THAT(float{place.y}, Catch::Matchers::WithinAbs(0.46875, 1.0e-4));
    CHECK(place.w < 0.0F);
    CHECK_THAT(float{tangent.x}, Catch::Matchers::WithinAbs(1.0, 1.0e-4));
}

}
