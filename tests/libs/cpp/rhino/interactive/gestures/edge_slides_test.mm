#include <catch2/catch_template_test_macros.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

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
#include <type_traits>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "rhino/interactive/gestures/inputs.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Geometry : std::uint8_t { curve, strip, strip_subd };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr auto prism_elevations = std::array{0.0, 2.0, 6.0};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sweep(std::span<const ON_3dPoint> section, std::span<const ON_3dVector> offsets, bool closed) -> ON_Mesh {
    ON_Mesh mesh;
    const auto width = static_cast<int>(section.size());
    const int edges = closed ? width : width - 1;
    std::ranges::for_each(std::views::indices(static_cast<int>(offsets.size()) * width),
        [&](int index) { REQUIRE(mesh.SetVertex(index, section[static_cast<std::size_t>(index % width)] + offsets[static_cast<std::size_t>(index / width)])); });
    std::ranges::for_each(std::views::indices((static_cast<int>(offsets.size()) - 1) * edges), [&](int face) {
        const int row = (face / edges) * width;
        const int first = row + face % edges;
        const int next = row + (face % edges + 1) % width;
        REQUIRE(mesh.SetQuad(face, first, next, next + width, first + width));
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

auto shaped(const ON_Mesh& mesh, std::type_identity<ON_Mesh>) -> std::unique_ptr<ON_Mesh> { return std::make_unique<ON_Mesh>(mesh); }

auto shaped(const ON_Mesh& mesh, std::type_identity<ON_SubD>) -> std::unique_ptr<ON_SubD> { return subd_of(mesh); }

auto geometry_of(Geometry source) -> std::unique_ptr<ON_Geometry> {
    const auto strip = [] static {
        return sweep(std::array{ON_3dPoint::Origin, ON_3dPoint{2.0, 0.0, 0.0}, ON_3dPoint{6.0, 0.0, 0.0}}, std::array{ON_3dVector::ZeroVector, ON_3dVector{0.0, 3.0, 0.0}}, false);
    };
    switch (source) {
    case Geometry::curve:
        return std::make_unique<ON_LineCurve>(ON_3dPoint::Origin, ON_3dPoint{1.0, 2.0, 3.0});
    case Geometry::strip:
        return shaped(strip(), std::type_identity<ON_Mesh>{});
    case Geometry::strip_subd:
        return shaped(strip(), std::type_identity<ON_SubD>{});
    }
    std::unreachable();
}

auto level(double z, double elevation) -> bool { return std::abs(z - elevation) <= tolerance; }

auto elevations(const ON_Mesh& mesh) -> std::vector<double> {
    return std::views::indices(mesh.VertexCount()) | std::views::transform([&mesh](int index) { return mesh.Vertex(index).z; }) | std::ranges::to<std::vector>();
}

auto elevations(const ON_SubD& subd) -> std::vector<double> {
    const ON_SubDVertexArray vertices = subd.VertexArray();
    return std::views::indices(vertices.VertexCount()) | std::views::transform([&vertices](unsigned int index) { return vertices[index]->ControlNetPoint().z; }) | std::ranges::to<std::vector>();
}

auto ring_of(const ON_Mesh& mesh, double elevation) -> std::vector<std::int32_t> {
    const ON_MeshTopology& topology = mesh.Topology();
    return std::views::indices(topology.TopEdgeCount()) | std::views::filter([&topology, elevation](int edge) {
        const auto& ends = topology.m_tope[edge].m_topvi;
        return level(topology.TopVertexPoint(ends[0]).z, elevation) && level(topology.TopVertexPoint(ends[1]).z, elevation);
    }) | std::ranges::to<std::vector<std::int32_t>>();
}

auto ring_of(const ON_SubD& subd, double elevation) -> std::vector<std::int32_t> {
    const ON_SubDEdgeArray edges = subd.EdgeArray();
    return std::views::indices(edges.EdgeCount()) | std::views::filter([&edges, elevation](unsigned int index) {
        const ON_SubDEdge* const edge = edges[index];
        return edge != nullptr && level(edge->Vertex(0)->ControlNetPoint().z, elevation) && level(edge->Vertex(1)->ControlNetPoint().z, elevation);
    }) | std::views::transform([&edges](unsigned int index) {
        return static_cast<std::int32_t>(edges[index]->m_id);
    }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A rejected edge selection publishes no slider and identifies the bad input", "[interactive][edge_slider]") {
    ON::Begin();
    const auto [source, edges, vertices, length, want] = GENERATE(table<Geometry, std::vector<std::int32_t>, std::vector<std::int32_t>, double, rhino_status>(
        {{Geometry::strip, {}, {}, tolerance, rhino_status_out_of_range},
            {Geometry::strip, {-1}, {}, tolerance, rhino_status_out_of_range},
            {Geometry::strip, {}, {100}, tolerance, rhino_status_out_of_range},
            {Geometry::strip_subd, {100}, {}, tolerance, rhino_status_out_of_range},
            {Geometry::strip_subd, {}, {-1}, tolerance, rhino_status_out_of_range},
            {Geometry::curve, {0}, {}, tolerance, rhino_status_mismatched},
            {Geometry::strip, {0}, {}, -tolerance, rhino_status_out_of_range},
            {Geometry::strip, {0}, {}, nan, rhino_status_invalid}}));
    CAPTURE(source, edges, vertices, length);
    std::unique_ptr<rhino_edge_slider, std::constant_wrapper<rhino_edge_slider_destroy>> slider;
    CHECK(rhino_edge_slider_create(geometry_of(source).get(), edges.data(), edges.size(), vertices.data(), vertices.size(), length, std::out_ptr(slider)) == want);
    CHECK(slider == nullptr);
}

TEMPLATE_LIST_TEST_CASE("Sliding a released mesh or SubD measures each side against its own edge length", "[interactive][edge_slider]", decltype(std::tuple<ON_Mesh, ON_SubD>{})) {
    ON::Begin();
    const std::array ring{ON_3dPoint::Origin, ON_3dPoint{4.0, 0.0, 0.0}, ON_3dPoint{4.0, 3.0, 0.0}, ON_3dPoint{0.0, 3.0, 0.0}};
    const auto levels = prism_elevations | std::views::transform([](double height) { return height * ON_3dVector::ZAxis; }) | std::ranges::to<std::vector>();
    auto source = shaped(sweep(ring, levels, true), std::type_identity<TestType>{});
    const auto selected = ring_of(*source, prism_elevations[1]);
    REQUIRE(selected.size() == ring.size());

    std::unique_ptr<rhino_edge_slider, std::constant_wrapper<rhino_edge_slider_destroy>> slider;
    REQUIRE(rhino_edge_slider_create(source.get(), selected.data(), selected.size(), nullptr, 0U, tolerance, std::out_ptr(slider)) == rhino_status_done);
    REQUIRE(slider != nullptr);
    source.reset();

    const double distance = GENERATE(0.5, 1.0, 1.5);
    CAPTURE(distance);
    const auto pick = [&slider, &ring](rhino_point point) {
        const auto settled = std::array{prism_elevations.front(), point.z, prism_elevations.back()} | std::views::transform([&ring](double elevation) {
            return std::views::repeat(elevation, ring.size());
        }) | std::views::join | std::ranges::to<std::vector>();
        const auto amount = [&](bool absolute) {
            rhino_edge_slide_track tracked{};
            const auto tracking = rhino_edge_slider_track(slider.get(), point, {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = absolute, .reserved = {}}, &tracked);
            const std::unique_ptr<ON_Geometry> slid{static_cast<ON_Geometry*>(tracked.geometry)};
            REQUIRE(tracking == rhino_status_done);
            REQUIRE(TestType::Cast(slid.get()) != nullptr);
            CHECK(slid->IsValid());
            CHECK_THAT(elevations(*TestType::Cast(slid.get())), Catch::Matchers::UnorderedRangeEquals(settled, test::Tolerance{tolerance}));
            CHECK(tracked.slide.absolute == absolute);
            return tracked.slide.amount;
        };
        return std::array{amount(true), amount(false)};
    };
    const auto below = pick({.x = 0.0, .y = 0.0, .z = prism_elevations[1] - distance});
    const auto above = pick({.x = 0.0, .y = 0.0, .z = prism_elevations[1] + distance});
    const auto expected = std::array{distance, distance / (prism_elevations[1] - prism_elevations.front()), distance, distance / (prism_elevations.back() - prism_elevations[1])};
    CHECK_THAT((std::array{std::abs(below[0]), std::abs(below[1]), std::abs(above[0]), std::abs(above[1])}), Catch::Matchers::RangeEquals(expected, test::Tolerance{tolerance}));
    CHECK(std::signbit(below[0]) == std::signbit(below[1]));
    CHECK(std::signbit(above[0]) == std::signbit(above[1]));
    CHECK(std::signbit(below[0]) != std::signbit(above[0]));
}

}
