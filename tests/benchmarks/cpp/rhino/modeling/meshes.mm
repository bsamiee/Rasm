#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::bench::modeling {

namespace {

auto terrain(int side, double lift) -> ON_Mesh {
    const int cells = side - 1;
    ON_Mesh mesh{2 * cells * cells, side * side, false, false};
    const auto vertices = std::ranges::all_of(std::views::indices(side * side), [&](int index) {
        const auto row = index / side;
        const double east = 8.0 * (index % side) / cells;
        const double north = 8.0 * row / cells;
        return mesh.SetVertex(index, ON_3dPoint{east, north, lift + 0.2 * std::sin(east) * std::cos(north)});
    });
    const auto faces = vertices && std::ranges::all_of(std::views::indices(cells * cells), [&](int index) {
        const int corner = index + index / cells;
        return mesh.SetTriangle(2 * index, corner, corner + 1, corner + side + 1) && mesh.SetTriangle(2 * index + 1, corner, corner + side + 1, corner + side);
    });
    return faces && mesh.ComputeVertexNormals() ? mesh : ON_Mesh{};
}

}

[[gnu::aligned(128)]] auto field(benchmark::State& state, std::optional<rasm_rhino_mesh_field> quantity) -> void {
    const auto mesh = terrain(static_cast<int>(state.range(0)), 0.0);
    const auto* const geometry = static_cast<const ON_Geometry*>(&mesh);
    const auto input = std::views::indices(mesh.VertexCount()) | std::views::transform([&](int index) { return mesh.Vertex(index).z; }) | std::ranges::to<std::vector>();
    ON_SimpleArray<double> values;
    double defect{};
    verify_oracle(state, !input.empty(), "terrain construction failed");
    const auto status = measure(state, [&] {
        return quantity ? rasm_rhino_modeling_mesh_field_read(geometry, *quantity, &values, &defect) : rasm_rhino_modeling_mesh_field_laplacian(geometry, input.data(), input.size(), &values);
    });
    verify_oracle(state,
        status == rasm_rhino_status_done && values.Count() == mesh.VertexCount() && std::isfinite(defect) && std::ranges::all_of(values, [](double value) { return std::isfinite(value); }),
        "mesh field omitted vertices or returned invalid values");
    processed(state, mesh.VertexCount(), input.size() * sizeof(double));
}

[[gnu::aligned(128)]] auto proximity(benchmark::State& state, bool threaded) -> void {
    const auto side = static_cast<int>(state.range(0));
    const auto first = terrain(side, 0.0);
    const auto second = terrain(side, 0.75);
    rasm_rhino_mesh_proximity nearest{};
    const auto status =
        measure(state, [&] { return rasm_rhino_modeling_meshes_closest_read(static_cast<const ON_Geometry*>(&first), static_cast<const ON_Geometry*>(&second), 1.0, threaded, &nearest); });
    const auto& [left, right] = nearest;
    const auto distance = std::hypot(left.point.x - right.point.x, left.point.y - right.point.y, left.point.z - right.point.z);
    verify_oracle(state, status == rasm_rhino_status_done && left.face >= 0 && right.face >= 0 && distance >= 0.349 && distance <= 0.751, "closest points exceeded the known terrain separation");
    const auto faces = first.FaceCount() + second.FaceCount();
    processed(state, faces, static_cast<std::int64_t>(sizeof(ON_MeshFace)) * faces);
}

[[gnu::aligned(128)]] auto track(benchmark::State& state, bool absolute) -> void {
    constexpr std::array levels{0.0, 2.0, 6.0};
    const auto sides = static_cast<int>(state.range(0));
    ON_Mesh mesh{2 * sides, 3 * sides, false, false};
    const auto vertices = std::ranges::all_of(std::views::indices(3 * sides), [&](int index) {
        const double angle = ON_2PI * (index % sides) / sides;
        return mesh.SetVertex(index, ON_3dPoint{4.0 * std::cos(angle), 4.0 * std::sin(angle), levels[static_cast<std::size_t>(index / sides)]});
    });
    const auto rings = vertices && std::ranges::all_of(std::views::indices(2 * sides), [&](int index) {
        const int next = (index / sides) * sides + (index + 1) % sides;
        return mesh.SetQuad(index, index, next, next + sides, index + sides);
    });
    const std::unique_ptr<ON_SubD> surface{rings ? ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr) : nullptr};
    const auto sleeve = surface ? std::optional<ON_SubD&>{*surface} : std::nullopt;
    verify_oracle(state, sleeve.has_value(), "could not construct the SubD sleeve");
    std::ranges::for_each(sleeve, [&](const ON_SubD& subd) {
        const auto edges = subd.EdgeArray();
        const auto selected = std::views::indices(edges.EdgeCount()) | std::views::filter([&](auto index) {
            const auto on_ring = [&](auto end) { return std::abs(edges[index]->Vertex(end)->ControlNetPoint().z - levels[1]) < ON_ZERO_TOLERANCE; };
            return on_ring(0U) && on_ring(1U);
        }) | std::views::transform([&](auto index) {
            return static_cast<int>(edges[index]->m_id);
        }) | std::ranges::to<std::vector>();
        std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> slider{nullptr, rasm_rhino_modeling_edge_slider_destroy};
        const auto created = rasm_rhino_modeling_edge_slider_create(&subd, selected.data(), selected.size(), nullptr, 0U, ON_ZERO_TOLERANCE, std::out_ptr(slider));
        verify_oracle(state, created == rasm_rhino_status_done && std::ssize(selected) == sides, "could not bind the middle edge ring");
        const rasm_rhino_edge_slide slide{.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = absolute, .reserved = {}};
        const auto moved = measure_batch(state, 2, [&] {
            return std::ranges::all_of(std::array{1.0, 3.0}, [&](double height) {
                rasm_rhino_edge_slider_track_result result{};
                const auto status = rasm_rhino_modeling_edge_slider_track(slider.get(), {.x = 4.0, .y = 0.0, .z = height}, slide, &result);
                const std::unique_ptr<ON_Geometry> geometry{static_cast<ON_Geometry*>(result.geometry)};
                const double expected = absolute ? 1.0 : height < levels[1] ? 0.5 : 0.25;
                return status == rasm_rhino_status_done && geometry && std::abs(std::abs(result.slide.amount) - expected) < ON_SQRT_EPSILON;
            });
        });
        verify_oracle(state, moved, "edge tracking disagreed with the signed ring displacement");
        processed(state, sides, static_cast<std::size_t>(sides) * sizeof(ON_3dPoint));
    });
}

}
