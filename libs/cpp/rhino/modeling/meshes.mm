#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mesh_location(const ON_Mesh& mesh, int face, const std::array<double, 4>& weights) -> std::expected<rasm_rhino_mesh_location, Refusal> {
    const auto* facet = mesh.m_F.At(face);
    return require(facet != nullptr && facet->IsValid(mesh.VertexCount()) && std::ranges::all_of(weights, [](double weight) { return weight >= -ON_SQRT_EPSILON && weight <= 1.0 + ON_SQRT_EPSILON; })
                       && std::abs(std::ranges::fold_left(weights, -1.0, std::plus{})) <= ON_SQRT_EPSILON && (!facet->IsTriangle() || std::abs(weights.back()) <= ON_SQRT_EPSILON),
        Refusal::failed)
        .and_then([&] {
            const auto position = std::ranges::fold_left(std::views::zip(weights, facet->vi), ON_3dVector::ZeroVector, [&](ON_3dVector sum, const auto& item) {
                const auto [weight, vertex] = item;
                return sum + weight * ON_3dVector{mesh.Vertex(vertex)};
            });
            const ON_3dPoint point{position};
            return require(point.IsValid(), Refusal::failed).transform([&] {
                return rasm_rhino_mesh_location{.point = std::bit_cast<rasm_rhino_point>(point), .face = face, .reserved = 0U, .weights = {weights[0], weights[1], weights[2], weights[3]}};
            });
        });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rasm_rhino_mesh_proximity, Refusal> {
    int face_a{-1};
    int face_b{-1};
    std::array<double, 4> a_weights{};
    std::array<double, 4> b_weights{};
    const auto search_radius = [&] {
        auto bounds = first.BoundingBox();
        return bounds.Union(second.BoundingBox()) ? std::nextafter(bounds.Diagonal().Length(), std::numeric_limits<double>::infinity()) : ON_UNSET_VALUE;
    };
    return require(!first.IsEmpty() && !second.IsEmpty() && first.IsValid() && second.IsValid(), Refusal::invalid)
        .and_then([&] {
            const auto radius = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE) ? search_radius() : limit;
            return require(ON_IsValid(radius) && radius >= 0.0, Refusal::invalid).and_then([&] {
                return require(ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &face_a, a_weights.data(), &face_b, b_weights.data()), Refusal::declined);
            });
        })
        .and_then([&] {
            return build_from([](rasm_rhino_mesh_location on_first, rasm_rhino_mesh_location on_second) { return rasm_rhino_mesh_proximity{.a = on_first, .b = on_second}; },
                mesh_location(first, face_a, a_weights),
                mesh_location(second, face_b, b_weights));
        });
}

auto collapse_vertex(const ON_Mesh& mesh, int vertex, int into) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const auto count = mesh.Topology().TopVertexCount();
    return require(vertex >= 0 && vertex < count && into >= -1 && into < count && vertex != into, Refusal::out_of_range).and_then([&] {
        return modify(std::make_unique<ON_Mesh>(mesh), [&](ON_Mesh& staged) { return RhinoCollapseMeshVertex(staged, vertex, into) && staged.IsValid(); });
    });
}

auto laplacian(const ON_Mesh& mesh, std::span<const double> field) -> std::expected<ON_SimpleArray<double>, Refusal> {
    const bool finite = std::transform_reduce(field.begin(), field.end(), true, std::bit_and<bool>{}, [](double value) static { return ON_IS_VALID(value); });
    return require(finite && std::cmp_equal(field.size(), mesh.Topology().TopVertexCount()), Refusal::mismatched)
        .and_then([&] { return simple_array_of(field); })
        .and_then([&](ON_SimpleArray<double> computed) { return require(RhinoApplyTopologyLaplacianToScalar(mesh, computed), Refusal::declined).transform([&] { return std::move(computed); }); });
}

template <bool ByTopology>
auto voronoi(const ON_Mesh& mesh, ON_SimpleArray<double>& values, double&) -> std::expected<void, Refusal> {
    return require(mesh.QuadCount() == 0, Refusal::mismatched).and_then([&] { return require(MeshVoronoiAreas(mesh, values, ByTopology), Refusal::declined); });
}

template <auto Compute>
auto curvature(const ON_Mesh& mesh, ON_SimpleArray<double>& values, double&) -> std::expected<void, Refusal> {
    return require(Compute(mesh, values), Refusal::declined);
}

auto gaussian(const ON_Mesh& mesh, ON_SimpleArray<double>& values, double& total_angle_defect) -> std::expected<void, Refusal> {
    return require(RhinoDiscreteGaussianMeshCurvature(mesh, values, &total_angle_defect), Refusal::declined);
}

constexpr Correspondence fields{
    Row{.encoded = rasm_rhino_mesh_field_voronoi, .decoded = &voronoi<false>},
    Row{.encoded = rasm_rhino_mesh_field_topology_voronoi, .decoded = &voronoi<true>},
    Row{.encoded = rasm_rhino_mesh_field_gaussian, .decoded = &gaussian},
    Row{.encoded = rasm_rhino_mesh_field_gaussian_boundary, .decoded = &curvature<&RhinoDiscreteGaussianMeshCurvatureIncludingNaked>},
    Row{.encoded = rasm_rhino_mesh_field_dihedral_mean, .decoded = &curvature<&RhinoDihedralMeanMeshCurvature>},
    Row{.encoded = rasm_rhino_mesh_field_dihedral_mean_boundary, .decoded = &curvature<&RhinoDihedralMeanMeshCurvatureIncludingNaked>},
    Row{.encoded = rasm_rhino_mesh_field_laplacian_mean, .decoded = &curvature<&RhinoLaplacianMeanMeshCurvature>},
};

static_assert(fields.rows.size() == magic_enum::enum_count<rasm_rhino_mesh_field>());

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_mesh_collapse_vertex(const void* mesh, int32_t vertex, int32_t into, void* _Nullable* _Nonnull result) noexcept {
    return boundary(borrowed(result), [=] { return geometry_of<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return collapse_vertex(source, vertex, into); }); });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_mesh_weld_edges(const void* mesh, const int32_t* _Nullable edges, size_t count, void* _Nullable* _Nonnull result) noexcept {
    return boundary(borrowed(result), [=] {
        return build_from(
            [&](const ON_Mesh& source, std::span<const int32_t> indices) {
                const auto edge_count = source.Topology().m_tope.Count();
                return require(!indices.empty() && std::ranges::all_of(indices, [&](int index) { return index >= 0 && index < edge_count; }), Refusal::out_of_range)
                    .and_then([&] { return simple_array_of(indices); })
                    .and_then([&](const ON_SimpleArray<int>& input) { return adopt(std::unique_ptr<ON_Geometry>{RhinoWeldMeshEdges(source, input)}); });
            },
            geometry_of<ON_Mesh>(mesh),
            elements_of(edges, count));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_mesh_join(const void* meshes, const rasm_rhino_color* _Nullable missing_colors, size_t count, void* _Nullable* _Nonnull result) noexcept {
    return boundary(
        borrowed(result),
        [=](const ON_SimpleArray<const ON_Mesh*>& sources) {
            return elements_of(missing_colors, count)
                .and_then([&](std::span<const rasm_rhino_color> colors) {
                    return require(colors.size() <= sources.UnsignedCount(), Refusal::mismatched).and_then([&] { return simple_array_of(colors, color_of); });
                })
                .and_then([&](const ON_SimpleArray<ON_Color>& defaults) {
                    return modify(std::make_unique<ON_Mesh>(),
                        [&](ON_Mesh& joined) { return RhinoJoinMeshesPreservingVertexAttributes(sources, joined, defaults.Count() == 0 ? nullptr : &defaults) && joined.IsValid(); });
                });
        },
        borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(meshes)));
}

extern "C" rasm_rhino_status rasm_rhino_modeling_meshes_closest_read(const void* first, const void* second, double limit, bool threaded, rasm_rhino_mesh_proximity* result) noexcept {
    return boundary(borrowed(result),
        [=] { return build_from([&](const ON_Mesh& mesh_a, const ON_Mesh& mesh_b) { return closest(mesh_a, mesh_b, limit, threaded); }, geometry_of<ON_Mesh>(first), geometry_of<ON_Mesh>(second)); });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_mesh_field_read(const void* mesh, rasm_rhino_mesh_field field, void* values, double* total_angle_defect) noexcept {
    return boundary(
        borrowed(total_angle_defect),
        [=](ON_SimpleArray<double>& out) {
            ON_SimpleArray<double> computed;
            double defect{};
            return build_from([&](const ON_Mesh& source, auto compute) { return compute(source, computed, defect); }, geometry_of<ON_Mesh>(mesh), fields.decode(field)).transform([&] {
                out = std::move(computed);
                return defect;
            });
        },
        borrowed(static_cast<ON_SimpleArray<double>*>(values)));
}

extern "C" rasm_rhino_status rasm_rhino_modeling_mesh_field_laplacian(const void* mesh, const double* _Nullable input, size_t count, void* values) noexcept {
    return boundary(
        [=](ON_SimpleArray<double>& out) {
            return build_from(laplacian, geometry_of<ON_Mesh>(mesh), elements_of(input, count)).transform([&](ON_SimpleArray<double> computed) { out = std::move(computed); });
        },
        borrowed(static_cast<ON_SimpleArray<double>*>(values)));
}

}
