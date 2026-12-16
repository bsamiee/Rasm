#include "rhino/modeling/proximity.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TREES]

auto build_tree(const ON_Object& geometry, values::Cancellation& cancellation) -> std::expected<void, values::Rhino_error> {
    const auto stop = cancellation.terminator();
    auto* const cancel = stop ? &*stop : nullptr;
    return values::require(!cancellation.requested(), values::Rhino_error::declined)
        .and_then([&] {
            return values::as<ON_Mesh>(geometry).transform([cancel](const ON_Mesh& mesh) { return mesh.MeshTree(true, cancel) != nullptr; }).or_else([&](values::Rhino_error) {
                return values::as<ON_Curve>(geometry).transform([](const ON_Curve& curve) static { return curve.SharedCurveTree() != nullptr; });
            });
        })
        .and_then([](bool built) static { return values::require(built, values::Rhino_error::declined); });
}

// --- [CLOSEST_POINTS]

auto mesh_location(const ON_Mesh& mesh, const rhino_mesh_location& location) -> std::expected<rhino_point, values::Rhino_error> {
    const std::span weights{location.weights};
    const double sum_error = std::abs(std::ranges::fold_left(weights, 0.0, std::plus{}) - 1.0);
    const auto [minimum, maximum] = std::ranges::minmax(weights);
    return values::present(mesh.m_F.At(location.face), values::Rhino_error::failed)
        .and_then([&](const ON_MeshFace& facet) {
            const bool triangle = facet.IsTriangle();
            return values::require(facet.IsValid(mesh.VertexCount()) && minimum >= -ON_SQRT_EPSILON && maximum <= 1.0 + ON_SQRT_EPSILON
                                       && sum_error <= ON_SQRT_EPSILON && (!triangle || std::abs(weights.back()) <= ON_SQRT_EPSILON),
                values::Rhino_error::failed)
                .and_then([&] {
                    // SetFacePoint evaluates single-precision vertices and demands exact bounds on each weight.
                    const bool sdk_weights = minimum >= 0.0 && maximum <= 1.0 && sum_error <= ON_ZERO_TOLERANCE && (!triangle || std::fpclassify(weights.back()) == FP_ZERO);
                    const auto evaluated = [&] {
                        ON_MESH_POINT point;
                        return values::require(point.SetFacePoint(&mesh, location.face, weights.data()), values::Rhino_error::failed).transform([&point] { return point.m_P; });
                    };
                    const auto interpolated = [&] -> std::expected<ON_3dPoint, values::Rhino_error> {
                        return ON_3dPoint{std::ranges::fold_left(std::views::zip(weights, facet.vi), ON_3dVector::ZeroVector, [&mesh](ON_3dVector sum, const auto& corner) {
                            const auto& [weight, vertex] = corner;
                            return sum + weight * ON_3dVector{mesh.Vertex(vertex)};
                        })};
                    };
                    return sdk_weights && !mesh.HasDoublePrecisionVertices() ? evaluated() : interpolated();
                });
        })
        .and_then([](const ON_3dPoint& point) static { return values::require(point.IsValid(), values::Rhino_error::failed).transform([&point] { return std::bit_cast<rhino_point>(point); }); });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rhino_mesh_proximity, values::Rhino_error> {
    rhino_mesh_proximity found{};
    const auto search_radius = [&] {
        auto bounds = first.BoundingBox();
        return bounds.Union(second.BoundingBox()) ? std::nextafter(bounds.Diagonal().Length(), std::numeric_limits<double>::infinity()) : ON_UNSET_VALUE;
    };
    const bool unbounded = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE);
    return values::require(!first.IsEmpty() && !second.IsEmpty() && first.IsValid() && second.IsValid(), values::Rhino_error::invalid)
        .and_then([&] {
            const auto radius = unbounded ? search_radius() : limit;
            return values::require(ON_IsValid(radius) && radius >= 0.0, values::Rhino_error::invalid).and_then([&] {
                return values::require(
                    ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &found.a.face, std::data(found.a.weights), &found.b.face, std::data(found.b.weights)), values::Rhino_error::declined);
            });
        })
        .and_then([&] {
            return values::build_from(
                [&found](rhino_point on_first, rhino_point on_second) {
                    found.a.point = on_first;
                    found.b.point = on_second;
                    return found;
                },
                mesh_location(first, found.a),
                mesh_location(second, found.b));
        })
        .and_then([&](const rhino_mesh_proximity& witness) {
            const auto first_point = std::bit_cast<ON_3dPoint>(witness.a.point);
            const auto second_point = std::bit_cast<ON_3dPoint>(witness.b.point);
            return values::require(unbounded || first_point.DistanceTo(second_point) <= limit, values::Rhino_error::declined).transform([&] { return witness; });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [TREES]

extern "C" rhino_status rhino_search_tree_build(const void* geometry, rhino_cancellation cancellation) noexcept {
    return values::boundary(
        [=](const ON_Object& lent) {
            values::Cancellation asked{cancellation};
            return build_tree(lent, asked);
        },
        values::borrowed(static_cast<const ON_Object*>(geometry)));
}

// --- [CLOSEST_POINTS]

extern "C" rhino_status rhino_closest_points_read(const void* first, const void* second, double limit, bool threaded, rhino_mesh_proximity* pair) noexcept {
    return values::boundary(values::borrowed(pair), [=] {
        return values::build_from([&](const ON_Mesh& mesh_a, const ON_Mesh& mesh_b) { return closest(mesh_a, mesh_b, limit, threaded); }, values::as<ON_Mesh>(first), values::as<ON_Mesh>(second));
    });
}

}
