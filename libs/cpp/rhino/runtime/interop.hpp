#pragma once

#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Face, typename Sdk>
concept Mirrors = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face>;

using Constraint = std::variant<std::monostate, ON_Line, ON_Arc, ON_Circle, ON_Plane, ON_Sphere, ON_Cylinder, std::shared_ptr<const ON_Curve>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(Mirrors<RasmRhinoUuid, ON_UUID> && offsetof(RasmRhinoUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(RasmRhinoUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(RasmRhinoUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Mirrors<RasmRhinoPoint, ON_3dPoint> && offsetof(RasmRhinoPoint, y) == offsetof(ON_3dPoint, y) && offsetof(RasmRhinoPoint, z) == offsetof(ON_3dPoint, z));
static_assert(Mirrors<RasmRhinoVector, ON_3dVector> && offsetof(RasmRhinoVector, y) == offsetof(ON_3dVector, y) && offsetof(RasmRhinoVector, z) == offsetof(ON_3dVector, z));
static_assert(Mirrors<RasmRhinoInterval, ON_Interval> && offsetof(RasmRhinoInterval, t1) == offsetof(ON_Interval, m_t) + sizeof(double));
static_assert(Mirrors<RasmRhinoLine, ON_Line> && offsetof(RasmRhinoLine, to) == offsetof(ON_Line, to));
static_assert(Mirrors<RasmRhinoPlane, ON_Plane> && offsetof(RasmRhinoPlane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(RasmRhinoPlane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(RasmRhinoPlane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(RasmRhinoPlane, equation) == offsetof(ON_Plane, plane_equation));
static_assert(Mirrors<RasmRhinoCircle, ON_Circle> && offsetof(RasmRhinoCircle, radius) == offsetof(ON_Circle, radius));
static_assert(Mirrors<RasmRhinoArc, ON_Arc> && offsetof(RasmRhinoArc, angle) == sizeof(ON_Circle));
static_assert(Mirrors<RasmRhinoEllipse, ON_Ellipse> && offsetof(RasmRhinoEllipse, radius1) == offsetof(ON_Ellipse, radius)
              && offsetof(RasmRhinoEllipse, radius2) == offsetof(ON_Ellipse, radius) + sizeof(double));
static_assert(Mirrors<RasmRhinoSphere, ON_Sphere> && offsetof(RasmRhinoSphere, radius) == offsetof(ON_Sphere, radius));
static_assert(Mirrors<RasmRhinoCylinder, ON_Cylinder> && offsetof(RasmRhinoCylinder, height1) == offsetof(ON_Cylinder, height)
              && offsetof(RasmRhinoCylinder, height2) == offsetof(ON_Cylinder, height) + sizeof(double));
static_assert(Mirrors<RasmRhinoXform, ON_Xform> && offsetof(RasmRhinoXform, xform) == offsetof(ON_Xform, m_xform));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Refusal> {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(serial);
    return document == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<CRhinoDoc>, Refusal>{*document};
}

inline auto object_of(const RasmRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    const CRhinoObject* const found = object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id));
    return found == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>{*found};
}

inline auto identity_of(const CRhinoObject& object) -> RasmRhinoObject { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<RasmRhinoUuid>(object.ModelObjectId())}; }

// --- [ELEMENTS]

template <typename Element, std::ranges::sized_range Range, typename Projection = std::identity>
    requires std::ranges::input_range<const Range> && std::regular_invocable<Projection&, std::ranges::range_reference_t<const Range>>
             && std::convertible_to<std::invoke_result_t<Projection&, std::ranges::range_reference_t<const Range>>, Element>
auto assign_range(ON_SimpleArray<Element>& array, const Range& range, Projection projection = {}) -> void {
    array.Empty();
    array.Reserve(static_cast<std::size_t>(std::ranges::size(range)));
    for (const auto& element : range) {
        array.Append(std::invoke(projection, element));
    }
}

template <std::ranges::sized_range Range, typename Projection = std::identity>
    requires std::ranges::input_range<const Range> && std::regular_invocable<Projection&, std::ranges::range_reference_t<const Range>>
auto simple_array_of(const Range& range, Projection projection = {}) {
    ON_SimpleArray<std::remove_cvref_t<std::invoke_result_t<Projection&, std::ranges::range_reference_t<const Range>>>> array;
    assign_range(array, range, projection);
    return array;
}

// --- [GEOMETRY]

template <typename Geometry>
    requires requires(const Geometry& geometry) {
        { geometry.IsValid() } -> std::convertible_to<bool>;
    }
auto check(const Geometry& geometry) -> std::expected<Geometry, Refusal> {
    return geometry.IsValid() ? std::expected<Geometry, Refusal>{geometry} : std::unexpected{Refusal::Invalid};
}

template <std::derived_from<ON_Object> Derived>
auto cast(const ON_Object& object) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    const Derived* const derived = Derived::Cast(&object);
    return derived == nullptr ? std::unexpected{Refusal::Mismatched} : std::expected<std::reference_wrapper<const Derived>, Refusal>{*derived};
}

inline auto duplicate_curve(const ON_Geometry& geometry) -> std::expected<std::unique_ptr<ON_Curve>, Refusal> {
    return cast<ON_Curve>(geometry).and_then([](const ON_Curve& curve) -> std::expected<std::unique_ptr<ON_Curve>, Refusal> {
        if (!curve.IsValid()) {
            return std::unexpected{Refusal::Invalid};
        }
        std::unique_ptr<ON_Curve> duplicate{curve.DuplicateCurve()};
        return duplicate ? std::expected<std::unique_ptr<ON_Curve>, Refusal>{std::move(duplicate)} : std::unexpected{Refusal::Declined};
    });
}

inline auto point_of(const RasmRhinoPoint& face) -> std::expected<ON_3dPoint, Refusal> { return check(std::bit_cast<ON_3dPoint>(face)); }

inline auto points_of(std::span<const RasmRhinoPoint> points) -> std::expected<std::vector<ON_3dPoint>, Refusal> { return decode_each(points, point_of); }

inline auto plane_of(const RasmRhinoPlane& face) -> std::expected<ON_Plane, Refusal> {
    ON_Plane plane;
    plane.origin = std::bit_cast<ON_3dPoint>(face.origin);
    plane.xaxis = std::bit_cast<ON_3dVector>(face.xaxis);
    plane.yaxis = std::bit_cast<ON_3dVector>(face.yaxis);
    plane.zaxis = std::bit_cast<ON_3dVector>(face.zaxis);
    return plane.UpdateEquation() && plane.IsValid() ? std::expected<ON_Plane, Refusal>{plane} : std::unexpected{Refusal::Invalid};
}

inline auto line_of(const RasmRhinoLine& face) -> std::expected<ON_Line, Refusal> { return check(ON_Line{std::bit_cast<ON_3dPoint>(face.from), std::bit_cast<ON_3dPoint>(face.to)}); }

template <typename Shape, typename Face>
    requires requires(Shape& shape, const Face& face) {
        plane_of(face.plane);
        shape.plane = ON_Plane{};
        shape.radius = face.radius;
    }
auto radial_of(const Face& face) -> std::expected<Shape, Refusal> {
    return plane_of(face.plane).and_then([radius = face.radius](const ON_Plane& plane) {
        Shape shape;
        shape.plane = plane;
        shape.radius = radius;
        return check(shape);
    });
}

inline auto circle_of(const RasmRhinoCircle& face) -> std::expected<ON_Circle, Refusal> { return radial_of<ON_Circle>(face); }

inline auto arc_of(const RasmRhinoArc& face) -> std::expected<ON_Arc, Refusal> {
    return radial_of<ON_Circle>(face).and_then([angle = std::bit_cast<ON_Interval>(face.angle)](const ON_Circle& circle) { return check(ON_Arc{circle, angle}); });
}

inline auto sphere_of(const RasmRhinoSphere& face) -> std::expected<ON_Sphere, Refusal> { return radial_of<ON_Sphere>(face); }

inline auto cylinder_of(const RasmRhinoCylinder& face) -> std::expected<ON_Cylinder, Refusal> {
    return circle_of(face.circle).and_then([&face](const ON_Circle& circle) {
        ON_Cylinder cylinder;
        cylinder.circle = circle;
        cylinder.height[0] = face.height1;
        cylinder.height[1] = face.height2;
        return check(cylinder);
    });
}

inline auto color_of(RasmRhinoColor face) -> ON_Color {
    const auto channel = [argb = face.argb](std::uint32_t shift) { return static_cast<int>((argb >> shift) & 0xFFU); };
    return ON_Color{channel(16U), channel(8U), channel(0U), 255 - channel(24U)};
}

inline auto constraint_of(const RasmRhinoConstraint& face) -> std::expected<Constraint, Refusal> {
    const auto wrap = [](auto geometry) { return Constraint{std::move(geometry)}; };
    switch (face.kind) {
    case RasmRhinoConstraintKindNone:
        return Constraint{std::monostate{}};
    case RasmRhinoConstraintKindLine:
        return line_of(face.geometry.line).transform(wrap);
    case RasmRhinoConstraintKindArc:
        return arc_of(face.geometry.arc).transform(wrap);
    case RasmRhinoConstraintKindCircle:
        return circle_of(face.geometry.circle).transform(wrap);
    case RasmRhinoConstraintKindPlane:
        return plane_of(face.geometry.plane).transform(wrap);
    case RasmRhinoConstraintKindSphere:
        return sphere_of(face.geometry.sphere).transform(wrap);
    case RasmRhinoConstraintKindCylinder:
        return cylinder_of(face.geometry.cylinder).transform(wrap);
    case RasmRhinoConstraintKindCurve:
        return duplicate_curve(*static_cast<const ON_Geometry*>(face.geometry.curve)).transform([](std::unique_ptr<ON_Curve> curve) {
            return Constraint{std::shared_ptr<const ON_Curve>{std::move(curve)}};
        });
    }
    return std::unexpected{Refusal::Invalid};
}

}
