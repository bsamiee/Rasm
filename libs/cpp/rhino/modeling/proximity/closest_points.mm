#include "rhino/modeling/proximity/closest_points.h"

#include <algorithm>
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
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mesh_location(const ON_Mesh& mesh, const rasm_rhino_mesh_location& location) -> std::expected<rasm_rhino_point, values::Rhino_error> {
    const auto near = [](double value, double target) static { return std::abs(value - target) <= ON_SQRT_EPSILON; };
    const auto& weights = location.weights;
    return values::present(mesh.m_F.At(location.face), values::Rhino_error::failed)
        .and_then([&](const ON_MeshFace& facet) {
            return values::require(facet.IsValid(mesh.VertexCount()) && std::ranges::all_of(weights, [](double weight) static { return weight >= -ON_SQRT_EPSILON && weight <= 1.0 + ON_SQRT_EPSILON; })
                                       && near(std::ranges::fold_left(weights, 0.0, std::plus{}), 1.0) && (!facet.IsTriangle() || near(weights[3], 0.0)),
                values::Rhino_error::failed)
                .transform([&] {
                    return ON_3dPoint{std::ranges::fold_left(std::views::zip(weights, facet.vi), ON_3dVector::ZeroVector, [&mesh](ON_3dVector sum, const auto& corner) {
                        const auto& [weight, vertex] = corner;
                        return sum + weight * ON_3dVector{mesh.Vertex(vertex)};
                    })};
                });
        })
        .and_then([](const ON_3dPoint& point) static { return values::require(point.IsValid(), values::Rhino_error::failed).transform([&point] { return std::bit_cast<rasm_rhino_point>(point); }); });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rasm_rhino_mesh_proximity, values::Rhino_error> {
    rasm_rhino_mesh_proximity found{};
    const auto search_radius = [&] {
        auto bounds = first.BoundingBox();
        return bounds.Union(second.BoundingBox()) ? std::nextafter(bounds.Diagonal().Length(), std::numeric_limits<double>::infinity()) : ON_UNSET_VALUE;
    };
    return values::require(!first.IsEmpty() && !second.IsEmpty() && first.IsValid() && second.IsValid(), values::Rhino_error::invalid)
        .and_then([&] {
            const auto radius = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE) ? search_radius() : limit;
            return values::require(ON_IsValid(radius) && radius >= 0.0, values::Rhino_error::invalid).and_then([&] {
                return values::require(ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &found.a.face, found.a.weights, &found.b.face, found.b.weights), values::Rhino_error::declined);
            });
        })
        .and_then([&] {
            return values::build_from(
                [&found](rasm_rhino_point on_first, rasm_rhino_point on_second) {
                    found.a.point = on_first;
                    found.b.point = on_second;
                    return found;
                },
                mesh_location(first, found.a),
                mesh_location(second, found.b));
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
