#include "rhino/modeling/proximity.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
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
            return values::as<ON_Mesh>(geometry)
                .transform([cancel](const ON_Mesh& mesh) { return mesh.MeshTree(true, cancel) != nullptr; })
                .or_else([&](values::Rhino_error) { return values::as<ON_Curve>(geometry).transform([](const ON_Curve& curve) static { return curve.SharedCurveTree() != nullptr; }); })
                .or_else([&](values::Rhino_error) { return values::as<ON_Surface>(geometry).transform([](const ON_Surface& surface) static { return surface.SharedSurfaceTree() != nullptr; }); });
        })
        .and_then([&](bool built) { return values::require(built && !cancellation.requested(), values::Rhino_error::declined); });
}

// --- [CLOSEST_POINTS]

auto mesh_location(const ON_Mesh& mesh, const rhino_mesh_location& location) -> std::expected<ON_3dPoint, values::Rhino_error> {
    const std::span weights{location.weights};
    const ON_Interval bounds{-ON_SQRT_EPSILON, 1.0 + ON_SQRT_EPSILON};
    return values::present(mesh.m_F.At(location.face), values::Rhino_error::failed).and_then([&](const ON_MeshFace& facet) {
        return values::require(facet.IsValid(mesh.VertexCount()) && std::ranges::all_of(weights, [&bounds](double weight) { return bounds.Includes(weight); })
                                   && std::abs(std::ranges::fold_left(weights, 0.0, std::plus{}) - 1.0) <= ON_SQRT_EPSILON && (!facet.IsTriangle() || std::abs(weights.back()) <= ON_SQRT_EPSILON),
            values::Rhino_error::failed)
            .and_then([&] {
                const auto& [first, second, third, fourth] = facet.vi;
                const ON_3dSimplex corners{mesh.Vertex(first), mesh.Vertex(second), mesh.Vertex(third), mesh.Vertex(fourth)};
                return values::check(corners.Evaluate(weights.data())).transform_error([](values::Rhino_error) static { return values::Rhino_error::failed; });
            });
    });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rhino_mesh_proximity, values::Rhino_error> {
    rhino_mesh_proximity found{};
    const bool unbounded = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE);
    return values::require(unbounded || (ON_IsValid(limit) && limit >= 0.0), values::Rhino_error::invalid)
        .and_then([&] { return values::require(first.IsNotEmpty() && second.IsNotEmpty() && first.IsValid() && second.IsValid(), values::Rhino_error::invalid); })
        .and_then([&] {
            const auto first_box = first.BoundingBox();
            const auto second_box = second.BoundingBox();
            const auto widest = std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0);
            const auto bound = unbounded ? first_box.MaximumDistanceTo(second_box) : limit;
            const auto radius = bound < widest ? std::nextafter(bound, widest) : widest;
            return values::require(unbounded || !first_box.IsFartherThan(radius, second_box), values::Rhino_error::declined)
                .and_then([&] {
                    return values::require(ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &found.a.face, std::data(found.a.weights), &found.b.face, std::data(found.b.weights)),
                        values::Rhino_error::declined);
                });
        })
        .and_then([&] {
            return values::build_from(
                [&](const ON_3dPoint& on_first, const ON_3dPoint& on_second) {
                    const auto separation = on_first.DistanceTo(on_second);
                    return values::require(ON_IsValid(separation) && (unbounded || separation <= limit), values::Rhino_error::declined).transform([&] {
                        found.a.point = std::bit_cast<rhino_point>(on_first);
                        found.b.point = std::bit_cast<rhino_point>(on_second);
                        return found;
                    });
                },
                mesh_location(first, found.a),
                mesh_location(second, found.b));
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
