#include "rhino/modeling/proximity/closest_points.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mesh_location(const ON_Mesh& mesh, int face, const std::array<double, 4>& weights) -> std::expected<rasm_rhino_mesh_location, values::Rhino_error> {
    const auto* facet = mesh.m_F.At(face);
    return values::require(facet != nullptr && facet->IsValid(mesh.VertexCount())
                               && std::ranges::all_of(weights, [](double weight) { return weight >= -ON_SQRT_EPSILON && weight <= 1.0 + ON_SQRT_EPSILON; })
                               && std::abs(std::ranges::fold_left(weights, -1.0, std::plus{})) <= ON_SQRT_EPSILON && (!facet->IsTriangle() || std::abs(weights.back()) <= ON_SQRT_EPSILON),
        values::Rhino_error::failed)
        .and_then([&] {
            const auto position = std::ranges::fold_left(std::views::zip(weights, facet->vi), ON_3dVector::ZeroVector, [&](ON_3dVector sum, const auto& item) {
                const auto [weight, vertex] = item;
                return sum + weight * ON_3dVector{mesh.Vertex(vertex)};
            });
            const ON_3dPoint point{position};
            return values::require(point.IsValid(), values::Rhino_error::failed).transform([&] {
                return rasm_rhino_mesh_location{.point = std::bit_cast<rasm_rhino_point>(point), .face = face, .reserved = 0U, .weights = {weights[0], weights[1], weights[2], weights[3]}};
            });
        });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rasm_rhino_mesh_proximity, values::Rhino_error> {
    int face_a{-1};
    int face_b{-1};
    std::array<double, 4> a_weights{};
    std::array<double, 4> b_weights{};
    const auto search_radius = [&] {
        auto bounds = first.BoundingBox();
        return bounds.Union(second.BoundingBox()) ? std::nextafter(bounds.Diagonal().Length(), std::numeric_limits<double>::infinity()) : ON_UNSET_VALUE;
    };
    return values::require(!first.IsEmpty() && !second.IsEmpty() && first.IsValid() && second.IsValid(), values::Rhino_error::invalid)
        .and_then([&] {
            const auto radius = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE) ? search_radius() : limit;
            return values::require(ON_IsValid(radius) && radius >= 0.0, values::Rhino_error::invalid).and_then([&] {
                return values::require(ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &face_a, a_weights.data(), &face_b, b_weights.data()), values::Rhino_error::declined);
            });
        })
        .and_then([&] {
            return values::build_from([](rasm_rhino_mesh_location on_first, rasm_rhino_mesh_location on_second) { return rasm_rhino_mesh_proximity{.a = on_first, .b = on_second}; },
                mesh_location(first, face_a, a_weights),
                mesh_location(second, face_b, b_weights));
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_closest_points_read(const void* first, const void* second, double limit, bool threaded, rasm_rhino_mesh_proximity* pair) noexcept {
    return values::boundary(values::borrowed(pair), [=] {
        return values::build_from([&](const ON_Mesh& mesh_a, const ON_Mesh& mesh_b) { return closest(mesh_a, mesh_b, limit, threaded); }, values::as<ON_Mesh>(first), values::as<ON_Mesh>(second));
    });
}

}
