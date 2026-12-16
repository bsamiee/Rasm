#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/interactive/gestures/inputs.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace {

using rasm::test::approx_vec;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Fixture : std::uint8_t { curve, strip, strip_subd };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr auto prism_ring = std::array{
    rasm_rhino_point{.x = 0.0, .y = 0.0, .z = 0.0}, rasm_rhino_point{.x = 4.0, .y = 0.0, .z = 0.0}, rasm_rhino_point{.x = 4.0, .y = 3.0, .z = 0.0}, rasm_rhino_point{.x = 0.0, .y = 3.0, .z = 0.0}
};
constexpr auto prism_elevations = std::array{0.0, 2.0, 6.0};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto line_curve() -> ON_NurbsCurve {
    ON_NurbsCurve curve{3, false, 2, 2};
    REQUIRE(curve.MakeClampedUniformKnotVector(1.0));
    REQUIRE(curve.SetCV(0, ON_3dPoint{2.0, 2.0, 0.0}));
    REQUIRE(curve.SetCV(1, ON_3dPoint{2.0, 8.0, 0.0}));
    REQUIRE(curve.IsValid());
    return curve;
}

auto mesh_strip() -> ON_Mesh {
    ON_Mesh mesh;
    const auto vertices = std::array{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 0.0}, ON_3dPoint{6.0, 0.0, 0.0}, ON_3dPoint{0.0, 3.0, 0.0}, ON_3dPoint{2.0, 3.0, 0.0}, ON_3dPoint{6.0, 3.0, 0.0}};
    std::ranges::for_each(std::views::zip(std::views::iota(0), vertices), [&mesh](const auto& indexed) {
        const auto& [index, point] = indexed;
        REQUIRE(mesh.SetVertex(index, point));
    });
    REQUIRE(mesh.SetQuad(0, 0, 1, 4, 3));
    REQUIRE(mesh.SetQuad(1, 1, 2, 5, 4));
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto prism_mesh() -> ON_Mesh {
    ON_Mesh mesh;
    constexpr auto ring_size = static_cast<int>(prism_ring.size());
    constexpr int vertex_count = static_cast<int>(prism_elevations.size()) * ring_size;
    std::ranges::for_each(std::views::indices(vertex_count), [&mesh](int vertex_index) {
        const auto row = static_cast<std::size_t>(vertex_index / ring_size);
        const auto column = static_cast<std::size_t>(vertex_index % ring_size);
        const auto& point = prism_ring[column];
        REQUIRE(mesh.SetVertex(vertex_index, ON_3dPoint{point.x, point.y, point.z + prism_elevations[row]}));
    });
    std::ranges::for_each(std::views::indices(8), [&mesh](int index) {
        const int next = ((index / 4) * 4) + ((index + 1) % 4);
        REQUIRE(mesh.SetQuad(index, index, next, next + 4, index + 4));
    });
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto subd_of(const ON_Mesh& mesh) -> std::unique_ptr<ON_SubD> {
    std::unique_ptr<ON_SubD> subd{ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr)};
    REQUIRE(subd != nullptr);
    REQUIRE(subd->IsValid());
    return subd;
}

auto fixture(Fixture kind) -> std::unique_ptr<ON_Geometry> {
    switch (kind) {
    case Fixture::curve:
        return std::make_unique<ON_NurbsCurve>(line_curve());
    case Fixture::strip:
        return std::make_unique<ON_Mesh>(mesh_strip());
    case Fixture::strip_subd:
        return subd_of(mesh_strip());
    }
    std::unreachable();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("edge slider refuses an empty or unknown selection, foreign geometry, and an invalid edge length", "[interactive][edge_slider]") {
    ON::Begin();
    const auto [source, edges, vertices, length, want] = GENERATE(table<Fixture, std::vector<std::int32_t>, std::vector<std::int32_t>, double, rasm_rhino_status>(
        {{Fixture::strip, {}, {}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip, {-1}, {}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip, {}, {100}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip_subd, {100}, {}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip_subd, {}, {-1}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::curve, {0}, {}, tolerance, rasm_rhino_status_mismatched},
            {Fixture::strip, {0}, {}, nan, rasm_rhino_status_invalid}}));
    CAPTURE(source, edges, vertices, length);
    const auto geometry = fixture(source);
    rasm_rhino_edge_slider* created{};
    const auto status = rasm_rhino_edge_slider_create(geometry.get(), edges.data(), edges.size(), vertices.data(), vertices.size(), length, &created);
    const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_edge_slider_destroy)> owned{created, rasm_rhino_edge_slider_destroy};
    CHECK(status == want);
}

TEST_CASE("a SubD edge slider outlives its source and measures picks on either side with opposite signs", "[interactive][edge_slider]") {
    ON::Begin();
    auto subd = subd_of(prism_mesh());
    const auto selected = [](const ON_SubDEdgeArray& edges) {
        return std::views::indices(edges.EdgeCount()) | std::views::filter([&edges](unsigned int index) {
            const ON_SubDEdge* const edge = edges[index];
            return edge != nullptr && std::abs(edge->Vertex(0)->ControlNetPoint().z - 2.0) <= tolerance && std::abs(edge->Vertex(1)->ControlNetPoint().z - 2.0) <= tolerance;
        }) | std::views::transform([&edges](unsigned int index) {
            return static_cast<std::int32_t>(edges[index]->m_id);
        }) | std::ranges::to<std::vector>();
    }(subd->EdgeArray());
    REQUIRE(selected.size() == prism_ring.size());

    rasm_rhino_edge_slider* created{};
    const auto status = rasm_rhino_edge_slider_create(subd.get(), selected.data(), selected.size(), nullptr, 0, tolerance, &created);
    const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_edge_slider_destroy)> slider{created, rasm_rhino_edge_slider_destroy};
    REQUIRE(status == rasm_rhino_status_done);
    subd.reset();

    const auto pick = [&slider](rasm_rhino_point point) {
        const auto amount = [&](bool absolute) {
            rasm_rhino_edge_slide_track tracked{};
            const auto tracking = rasm_rhino_edge_slider_track(slider.get(), point, {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = absolute, .reserved = {}}, &tracked);
            const std::unique_ptr<ON_Geometry> slid{static_cast<ON_Geometry*>(tracked.geometry)};
            REQUIRE(tracking == rasm_rhino_status_done);
            return tracked.slide.amount;
        };
        return std::array{amount(true), amount(false)};
    };
    const auto below = pick({.x = 0.0, .y = 0.0, .z = 1.0});
    const auto above = pick({.x = 0.0, .y = 0.0, .z = 3.0});
    CHECK_THAT(std::to_array({std::abs(below[0]), std::abs(below[1]), std::abs(above[0]), std::abs(above[1])}), approx_vec(std::array{1.0, 0.5, 1.0, 0.25}, tolerance, 0.0));
    CHECK(std::signbit(below[0]) == std::signbit(below[1]));
    CHECK(std::signbit(above[0]) == std::signbit(above[1]));
    CHECK(std::signbit(below[0]) != std::signbit(above[0]));
}

}
