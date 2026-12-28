#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <span>
#include <thread>

#include "geometry/meshes/body.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Row>
auto viewed(const Row* _Nonnull first, std::size_t count) -> std::span<const Row> {
#pragma clang unsafe_buffer_usage begin
    return {first, count};
#pragma clang unsafe_buffer_usage end
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto unit_box() -> Solid { return box({}, {.x = 1.0F, .y = 1.0F, .z = 1.0F}); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("the mesh whose rows are refused is named, a stretched placement is refused, and abandoned work leaves no shape") {
    const auto whole = unit_box();
    auto torn = whole;
    torn.triangles.back() = 8U;
    auto lost = whole;
    lost.positions.back().x = std::numeric_limits<float>::quiet_NaN();
    const auto refusal = [&](const Solid& second) {
        const std::array bodies{whole.body(), second.body()};
        std::size_t refused{};
        std::array<mesh_shape*, 2> made{};
        REQUIRE(mesh_shapes_create(bodies.data(), bodies.size(), nullptr, nullptr, &refused, made.data()) == mesh_status_invalid);
        CHECK(made == std::array<mesh_shape*, 2>{});
        return refused;
    };
    CHECK(refusal(torn) == 1UZ);
    CHECK(refusal(lost) == 1UZ);
    const mesh_frame stretched{.x = {.x = 2.0F}, .y = {.y = 1.0F}, .z = {.z = 1.0F}, .origin = {}};
    CHECK(staged(std::span{&whole, 1UZ}, stretched).error_or(mesh_status_done) == mesh_status_invalid);
    const auto body = whole.body();
    const std::uint32_t cancelled = 1U;
    mesh_shape* made{};
    CHECK(mesh_shapes_create(&body, 1UZ, &cancelled, nullptr, nullptr, &made) == mesh_status_cancelled);
    CHECK(made == nullptr);
}

TEST_CASE("preparation one caller ends is made whole for the next, and tells how far it is") {
    const auto stage = required(staged(std::array{sheet(300U, 300U, [](float u, float v) static { return packed_float3{.x = u, .y = v, .z = 0.0F}; })}));
    const auto& shape = *stage.shapes.front();
    const mesh_edge* edges{};
    const std::uint32_t* sides{};
    std::size_t count{};
    std::uint32_t cancelled{};
    double share{};
    std::atomic<bool> ended{};
    mesh_status first{};
    {
        const std::jthread watch{[&] {
            while (!ended.load(std::memory_order_acquire) && std::atomic_ref{share}.load(std::memory_order_relaxed) <= 0.0) {
                std::this_thread::yield();
            }
            std::atomic_ref{cancelled}.store(1U, std::memory_order_relaxed);
        }};
        first = mesh_shape_edges_read(&shape, &cancelled, &share, &edges, &count, &sides);
        ended.store(true, std::memory_order_release);
    }
    CHECK((first == mesh_status_cancelled ? share < 1.0 && edges == nullptr : first == mesh_status_done));
    CHECK(share > 0.0);
    REQUIRE(mesh_shape_edges_read(&shape, nullptr, &share, &edges, &count, &sides) == mesh_status_done);
    CHECK(count == 300UZ * (3UZ * 300UZ + 2UZ));
    CHECK_THAT(share, Catch::Matchers::WithinAbs(1.0, 0.0));
}

TEST_CASE("a mirrored frame scales the shape to meters and keeps its outside out") {
    auto drawn = box({}, {.x = 1000.0F, .y = 1000.0F, .z = 1000.0F});
    drawn.frame = mesh_frame{.x = {.x = -0.001F}, .y = {.y = 0.001F}, .z = {.z = 0.001F}, .origin = {.x = 5.0F}};
    const auto stage = required(staged(std::array{drawn}));
    const auto site = site_near(*stage.scene, {.x = 5.2F, .y = 0.5F, .z = 0.5F});
    packed_float4 place{};
    packed_float4 normal{};
    const auto places = listed(*stage.scene, std::span{&site, 1UZ});
    REQUIRE(mesh_sites_read(&places, mesh_space_scene, {}, nullptr, nullptr, &place, &normal, nullptr, nullptr, nullptr) == mesh_status_done);
    CHECK_THAT(float{place.x}, Catch::Matchers::WithinAbs(5.0, 1.0e-5));
    CHECK_THAT(float{normal.x}, Catch::Matchers::WithinAbs(1.0, 1.0e-5));
}

TEST_CASE("a part keeps its identity while the body moves and another part changes") {
    const auto post = unit_box();
    const auto short_rail = box({.x = 3.0F, .y = 0.0F, .z = 0.0F}, {.x = 4.0F, .y = 1.0F, .z = 1.0F});
    const auto long_rail = box({.x = 2.0F, .y = 0.0F, .z = 0.0F}, {.x = 9.0F, .y = 1.0F, .z = 1.0F});
    const auto before = short_rail + post;
    const mesh_frame moved{.x = {.y = 1.0F}, .y = {.x = -1.0F}, .z = {.z = 1.0F}, .origin = {.x = 20.0F}};
    const auto name = [](const Solid& solid, const mesh_frame& frame, packed_float3 point) static {
        const auto stage = required(staged(std::array{solid}, frame));
        const auto site = site_near(*stage.scene, point);
        std::uint32_t part{};
        const auto places = listed(*stage.scene, std::span{&site, 1UZ});
        REQUIRE(mesh_sites_read(&places, mesh_space_scene, {}, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, &part) == mesh_status_done);
        return part;
    };
    const auto first = name(before, upright, {.x = 0.5F, .y = 0.5F, .z = 1.0F});
    CHECK(first == name(post + long_rail, moved, {.x = 19.5F, .y = 0.5F, .z = 1.0F}));
    CHECK(first != name(before, upright, {.x = 3.5F, .y = 0.5F, .z = 1.0F}));
}

TEST_CASE("the nearest other body is found within reach, and the largest number stands for none") {
    const auto stage = required(staged(std::array{unit_box(), box({.x = 1.5F, .y = 0.0F, .z = 0.0F}, {.x = 2.0F, .y = 1.0F, .z = 1.0F})}));
    const packed_float3 point{.x = 1.0F, .y = 0.5F, .z = 0.5F};
    const auto beside = [&](float reach) {
        mesh_site site{};
        float distance{};
        REQUIRE(mesh_sites_find(stage.scene.get(), &point, 1UZ, none, 0U, reach, nullptr, nullptr, &site, &distance) == mesh_status_done);
        CHECK(site.body == (distance <= reach ? 1U : none));
        return distance;
    };
    CHECK_THAT(beside(1.0F), Catch::Matchers::WithinAbs(0.5, 1.0e-6));
    CHECK(beside(0.4F) >= std::numeric_limits<float>::max());
}

TEST_CASE("faces that repeat their vertices still share their edges, named by the first vertex at each place") {
    const auto whole = unit_box();
    auto split = whole;
    split.positions.append_range(whole.positions);
    std::ranges::for_each(std::span{split.triangles}.last(18UZ), [](std::uint32_t& vertex) static { vertex += 8U; });
    const auto stage = required(staged(std::array{split}));
    const mesh_edge* edges{};
    const std::uint32_t* sides{};
    std::size_t count{};
    REQUIRE(mesh_shape_edges_read(stage.shapes.front().get(), nullptr, nullptr, &edges, &count, &sides) == mesh_status_done);
    REQUIRE(count == 18UZ);
    CHECK(std::ranges::all_of(viewed(edges, count), [](const mesh_edge& edge) static { return edge.ends[0] < 8U && edge.ends[1] < 8U && edge.faces[1] != none; }));
    CHECK(std::ranges::all_of(viewed(sides, 36UZ), [&](std::uint32_t side) { return side < count; }));
}

}
