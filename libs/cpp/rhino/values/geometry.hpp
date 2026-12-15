#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/objects.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Interface, typename Sdk>
concept Same_layout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(Same_layout<rasm_rhino_uuid, ON_UUID> && offsetof(rasm_rhino_uuid, data2) == offsetof(ON_UUID, Data2) && offsetof(rasm_rhino_uuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(rasm_rhino_uuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Same_layout<rasm_rhino_component_index, ON_COMPONENT_INDEX> && offsetof(rasm_rhino_component_index, index) == offsetof(ON_COMPONENT_INDEX, m_index));
static_assert(Same_layout<rasm_rhino_point, ON_3dPoint> && offsetof(rasm_rhino_point, y) == offsetof(ON_3dPoint, y) && offsetof(rasm_rhino_point, z) == offsetof(ON_3dPoint, z));
static_assert(Same_layout<rasm_rhino_vector, ON_3dVector> && offsetof(rasm_rhino_vector, y) == offsetof(ON_3dVector, y) && offsetof(rasm_rhino_vector, z) == offsetof(ON_3dVector, z));
static_assert(Same_layout<rasm_rhino_vector2d, ON_2dVector> && offsetof(rasm_rhino_vector2d, y) == offsetof(ON_2dVector, y));
static_assert(Same_layout<rasm_rhino_interval, ON_Interval> && offsetof(rasm_rhino_interval, t1) == offsetof(ON_Interval, m_t) + sizeof(double));
static_assert(Same_layout<rasm_rhino_bounding_box, ON_BoundingBox> && offsetof(rasm_rhino_bounding_box, max) == offsetof(ON_BoundingBox, m_max));
static_assert(Same_layout<rasm_rhino_line, ON_Line> && offsetof(rasm_rhino_line, to) == offsetof(ON_Line, to));
static_assert(Same_layout<rasm_rhino_plane, ON_Plane> && offsetof(rasm_rhino_plane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(rasm_rhino_plane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(rasm_rhino_plane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(rasm_rhino_plane, equation) == offsetof(ON_Plane, plane_equation));
static_assert(Same_layout<rasm_rhino_xform, ON_Xform> && offsetof(rasm_rhino_xform, xform) == offsetof(ON_Xform, m_xform));
static_assert(Same_layout<rasm_rhino_circle, ON_Circle> && offsetof(rasm_rhino_circle, radius) == offsetof(ON_Circle, radius));
static_assert(Same_layout<rasm_rhino_arc, ON_Arc> && offsetof(rasm_rhino_arc, angle) == sizeof(ON_Circle));
static_assert(Same_layout<rasm_rhino_ellipse, ON_Ellipse> && offsetof(rasm_rhino_ellipse, radius1) == offsetof(ON_Ellipse, radius)
              && offsetof(rasm_rhino_ellipse, radius2) == offsetof(ON_Ellipse, radius) + sizeof(double));
static_assert(Same_layout<rasm_rhino_sphere, ON_Sphere> && offsetof(rasm_rhino_sphere, radius) == offsetof(ON_Sphere, radius));
static_assert(Same_layout<rasm_rhino_cylinder, ON_Cylinder> && offsetof(rasm_rhino_cylinder, height1) == offsetof(ON_Cylinder, height)
              && offsetof(rasm_rhino_cylinder, height2) == offsetof(ON_Cylinder, height) + sizeof(double));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

template <typename Element, std::ranges::sized_range Range, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity>
    requires std::convertible_to<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>, Element>
auto assign_range(ON_SimpleArray<Element>& array, const Range& range, Projection projection = {}) -> std::expected<void, Rhino_error> {
    const auto count = static_cast<std::size_t>(std::ranges::size(range));
    return require(std::in_range<int>(count) && (count == 0U || array.Reserve(count) != nullptr), Rhino_error::out_of_memory).transform([&] {
        array.SetCount(static_cast<int>(count));
        std::ranges::transform(range, array.Array(), projection);
    });
}

template <std::ranges::sized_range Range,
    std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity,
    typename Element = std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>>>
auto simple_array_of(const Range& range, Projection projection = {}) -> std::expected<ON_SimpleArray<Element>, Rhino_error> {
    ON_SimpleArray<Element> array;
    return assign_range(array, range, projection).transform([&] { return std::move(array); });
}

// --- [SCALARS]

inline auto valid(double value) noexcept -> std::expected<double, Rhino_error> {
    return value > ON_UNSET_VALUE && value < ON_UNSET_POSITIVE_VALUE ? std::expected<double, Rhino_error>{value} : std::unexpected{Rhino_error::invalid};
}

inline auto positive(double value) noexcept -> std::expected<double, Rhino_error> {
    return valid(value).and_then([](double held) static { return held > 0.0 ? std::expected<double, Rhino_error>{held} : std::unexpected{Rhino_error::out_of_range}; });
}

// --- [GEOMETRY]

template <typename Geometry>
    requires requires(const Geometry& geometry) {
        { geometry.IsValid() } -> std::convertible_to<bool>;
    }
auto check(const Geometry& geometry) -> std::expected<Geometry, Rhino_error> {
    return geometry.IsValid() ? std::expected<Geometry, Rhino_error>{geometry} : std::unexpected{Rhino_error::invalid};
}

template <std::derived_from<ON_Object> Derived>
auto as(const ON_Object& object [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Rhino_error> {
    return present(Derived::Cast(&object), Rhino_error::mismatched);
}

template <std::derived_from<ON_Object> Derived>
auto as(const void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Rhino_error> {
    return present(static_cast<const ON_Object*>(lent), Rhino_error::invalid).and_then([](const ON_Object& object) { return as<Derived>(object); });
}

inline auto adopt(std::unique_ptr<ON_Geometry> geometry) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return geometry == nullptr ? std::unexpected{Rhino_error::declined} : std::expected<std::unique_ptr<ON_Geometry>, Rhino_error>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return geometry != nullptr && std::invoke(modification, *geometry) ? std::expected<std::unique_ptr<ON_Geometry>, Rhino_error>{std::move(geometry)} : std::unexpected{Rhino_error::declined};
}

inline auto point_of(const rasm_rhino_point& point) -> std::expected<ON_3dPoint, Rhino_error> { return check(std::bit_cast<ON_3dPoint>(point)); }

inline auto points_of(std::span<const rasm_rhino_point> points) -> std::expected<std::vector<ON_3dPoint>, Rhino_error> { return traverse(points, point_of); }

inline auto plane_of(const rasm_rhino_plane& plane) -> std::expected<ON_Plane, Rhino_error> {
    ON_Plane decoded;
    decoded.origin = std::bit_cast<ON_3dPoint>(plane.origin);
    decoded.xaxis = std::bit_cast<ON_3dVector>(plane.xaxis);
    decoded.yaxis = std::bit_cast<ON_3dVector>(plane.yaxis);
    decoded.zaxis = std::bit_cast<ON_3dVector>(plane.zaxis);
    return decoded.UpdateEquation() && decoded.IsValid() ? std::expected<ON_Plane, Rhino_error>{decoded} : std::unexpected{Rhino_error::invalid};
}

inline auto line_of(const rasm_rhino_line& line) -> std::expected<ON_Line, Rhino_error> { return check(ON_Line{std::bit_cast<ON_3dPoint>(line.from), std::bit_cast<ON_3dPoint>(line.to)}); }

template <typename Shape, typename Radial>
    requires requires(Shape& shape, const Radial& radial) {
        plane_of(radial.plane);
        shape.plane = ON_Plane{};
        shape.radius = radial.radius;
    }
auto radial_of(const Radial& radial) -> std::expected<Shape, Rhino_error> {
    return plane_of(radial.plane).and_then([radius = radial.radius](const ON_Plane& plane) {
        Shape shape;
        shape.plane = plane;
        shape.radius = radius;
        return check(shape);
    });
}

inline auto circle_of(const rasm_rhino_circle& circle) -> std::expected<ON_Circle, Rhino_error> { return radial_of<ON_Circle>(circle); }

inline auto arc_of(const rasm_rhino_arc& arc) -> std::expected<ON_Arc, Rhino_error> {
    return radial_of<ON_Circle>(arc).and_then([angle = std::bit_cast<ON_Interval>(arc.angle)](const ON_Circle& circle) {
        ON_Arc decoded;
        return decoded.Create(circle, angle) ? std::expected<ON_Arc, Rhino_error>{decoded} : std::unexpected{Rhino_error::invalid};
    });
}

inline auto sphere_of(const rasm_rhino_sphere& sphere) -> std::expected<ON_Sphere, Rhino_error> { return radial_of<ON_Sphere>(sphere); }

inline auto cylinder_of(const rasm_rhino_cylinder& cylinder) -> std::expected<ON_Cylinder, Rhino_error> {
    return circle_of(cylinder.circle).and_then([&cylinder](const ON_Circle& circle) {
        const ON_Interval heights{cylinder.height1, cylinder.height2};
        return require(heights.IsValid() && !heights.IsDecreasing(), Rhino_error::invalid).and_then([&] {
            ON_Cylinder decoded;
            decoded.circle = circle;
            decoded.height[0] = cylinder.height1;
            decoded.height[1] = cylinder.height2;
            return check(decoded);
        });
    });
}

}
