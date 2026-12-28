#include <catch2/catch_message.hpp>
#include <catch2/catch_template_test_macros.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <tuple>
#include <vector>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/modeling/meshes.h"
#include "testing/string_makers.hpp"
#include "testing/tolerance.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr std::array elevations{0.0, 2.0, 6.0};
constexpr int sides = 4;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto heights_of(const ON_Mesh& mesh) -> std::vector<double> {
    return std::views::indices(mesh.VertexCount()) | std::views::transform([&mesh](int index) { return mesh.Vertex(index).z; }) | std::ranges::to<std::vector>();
}

auto heights_of(const ON_SubD& subd) -> std::vector<double> {
    const ON_SubDVertexArray vertices = subd.VertexArray();
    return std::views::indices(vertices.VertexCount()) | std::views::transform([&vertices](unsigned int index) { return vertices[index]->ControlNetPoint().z; }) | std::ranges::to<std::vector>();
}

auto middle_ring_of(const ON_Mesh& mesh) -> std::vector<std::int32_t> {
    const ON_MeshTopology& topology = mesh.Topology();
    return std::views::indices(topology.TopEdgeCount()) | std::views::filter([&topology](int edge) {
        return std::ranges::all_of(topology.m_tope[edge].m_topvi, [&topology](int vertex) { return std::abs(topology.TopVertexPoint(vertex).z - elevations[1]) <= tolerance; });
    }) | std::ranges::to<std::vector<std::int32_t>>();
}

auto middle_ring_of(const ON_SubD& subd) -> std::vector<std::int32_t> {
    const ON_SubDEdgeArray edges = subd.EdgeArray();
    return std::views::indices(edges.EdgeCount()) | std::views::filter([&edges](unsigned int index) {
        return std::ranges::all_of(edges[index]->m_vertex, [](const ON_SubDVertex* vertex) static { return std::abs(vertex->ControlNetPoint().z - elevations[1]) <= tolerance; });
    }) | std::views::transform([&edges](unsigned int index) {
        return static_cast<std::int32_t>(edges[index]->m_id);
    }) | std::ranges::to<std::vector>();
}

// --- [FIXTURES] ------------------------------------------------------------------------

template <std::same_as<ON_Mesh> Shape = ON_Mesh>
auto tube() -> std::unique_ptr<ON_Mesh> {
    const std::array section{ON_3dPoint::Origin, ON_3dPoint{4.0, 0.0, 0.0}, ON_3dPoint{4.0, 3.0, 0.0}, ON_3dPoint{0.0, 3.0, 0.0}};
    constexpr int levels = static_cast<int>(elevations.size());
    auto mesh = std::make_unique<ON_Mesh>((levels - 1) * sides, levels * sides, false, false);
    std::ranges::for_each(std::views::indices(levels * sides),
        [&](int vertex) { REQUIRE(mesh->SetVertex(vertex, section[static_cast<std::size_t>(vertex % sides)] + elevations[static_cast<std::size_t>(vertex / sides)] * ON_3dVector::ZAxis)); });
    std::ranges::for_each(std::views::indices((levels - 1) * sides), [&](int face) {
        const int next = face / sides * sides + (face + 1) % sides;
        REQUIRE(mesh->SetQuad(face, face, next, next + sides, face + sides));
    });
    REQUIRE(mesh->IsValid());
    return mesh;
}

template <std::same_as<ON_SubD> Shape>
auto tube() -> std::unique_ptr<ON_SubD> {
    const auto mesh = tube();
    std::unique_ptr<ON_SubD> subd{ON_SubD::CreateFromMesh(mesh.get(), nullptr, nullptr)};
    REQUIRE((subd != nullptr && subd->IsValid()));
    return subd;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An edge slider refuses a selection or a shortest length it cannot use, and geometry without edges to slide", "[rhino][edge_slider]") {
    ON::Begin();
    const auto [edges, shortest, want] = GENERATE(table<std::vector<std::int32_t>, double, rhino_status>(
        {{std::vector<std::int32_t>{}, tolerance, rhino_status_out_of_range},
            {{-1}, tolerance, rhino_status_out_of_range},
            {{100}, tolerance, rhino_status_out_of_range},
            {{0}, -tolerance, rhino_status_out_of_range},
            {{0}, ON_DBL_QNAN, rhino_status_invalid}}));
    CAPTURE(edges, shortest);
    const auto mesh = tube();
    std::unique_ptr<rhino_edge_slider, std::constant_wrapper<rhino_edge_slider_destroy>> slider;
    CHECK(rhino_edge_slider_create(mesh.get(), edges.data(), edges.size(), nullptr, 0U, shortest, std::out_ptr(slider)) == want);
    CHECK(slider == nullptr);
    const ON_LineCurve line{ON_3dPoint::Origin, ON_3dPoint{1.0, 2.0, 3.0}};
    constexpr std::int32_t first{0};
    CHECK(rhino_edge_slider_create(&line, &first, 1U, nullptr, 0U, tolerance, std::out_ptr(slider)) == rhino_status_mismatched);
}

TEMPLATE_LIST_TEST_CASE("Sliding a released mesh or SubD measures each side against its own edge length", "[rhino][edge_slider]", decltype(std::tuple<ON_Mesh, ON_SubD>{})) {
    ON::Begin();
    auto source = tube<TestType>();
    const auto ring = middle_ring_of(*source);
    REQUIRE(ring.size() == std::size_t{sides});
    std::unique_ptr<rhino_edge_slider, std::constant_wrapper<rhino_edge_slider_destroy>> slider;
    REQUIRE(rhino_edge_slider_create(source.get(), ring.data(), ring.size(), nullptr, 0U, tolerance, std::out_ptr(slider)) == rhino_status_done);
    source.reset();

    constexpr double distance = 1.5;
    const auto slid_to = [&slider](double elevation, bool absolute) {
        const rhino_point toward{.x = 0.0, .y = 0.0, .z = elevation};
        rhino_edge_slide_result followed{};
        const auto status = rhino_edge_slider_slide(slider.get(), {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = absolute, .reserved = {}}, &toward, &followed);
        const std::unique_ptr<ON_Geometry> slid{followed.geometry};
        REQUIRE(status == rhino_status_done);
        const auto* const geometry = TestType::Cast(slid.get());
        REQUIRE(geometry != nullptr);
        CHECK(geometry->IsValid());
        const auto settled = std::array{elevations.front(), elevation, elevations.back()} | std::views::transform([](double height) static {
            return std::views::repeat(height, sides);
        }) | std::views::join | std::ranges::to<std::vector>();
        CHECK_THAT(heights_of(*geometry), Catch::Matchers::UnorderedRangeEquals(settled, test::Tolerance{tolerance}));
        return followed.amount;
    };
    const std::array amounts{slid_to(elevations[1] - distance, true), slid_to(elevations[1] - distance, false), slid_to(elevations[1] + distance, true), slid_to(elevations[1] + distance, false)};
    const auto below = std::copysign(1.0, amounts[0]);
    const std::array expected{below * distance, below * distance / (elevations[1] - elevations[0]), -below * distance, -below * distance / (elevations[2] - elevations[1])};
    CHECK_THAT(amounts, Catch::Matchers::RangeEquals(expected, test::Tolerance{tolerance}));
}
