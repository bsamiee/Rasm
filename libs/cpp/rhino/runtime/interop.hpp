#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Unit, typename Code>
using Conversion = auto(int, const Unit*, int, Code*, int, unsigned int*, unsigned int, ON__UINT32, const Unit**) -> int;

template <typename Face, typename Sdk>
concept SameLayout = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face>;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(SameLayout<RasmRhinoUuid, ON_UUID> && offsetof(RasmRhinoUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(RasmRhinoUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(RasmRhinoUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(SameLayout<RasmRhinoPoint, ON_3dPoint> && offsetof(RasmRhinoPoint, y) == offsetof(ON_3dPoint, y) && offsetof(RasmRhinoPoint, z) == offsetof(ON_3dPoint, z));
static_assert(SameLayout<RasmRhinoVector, ON_3dVector> && offsetof(RasmRhinoVector, y) == offsetof(ON_3dVector, y) && offsetof(RasmRhinoVector, z) == offsetof(ON_3dVector, z));
static_assert(SameLayout<RasmRhinoInterval, ON_Interval> && offsetof(RasmRhinoInterval, t1) == offsetof(ON_Interval, m_t) + sizeof(double));
static_assert(SameLayout<RasmRhinoBoundingBox, ON_BoundingBox> && offsetof(RasmRhinoBoundingBox, max) == offsetof(ON_BoundingBox, m_max));
static_assert(SameLayout<RasmRhinoLine, ON_Line> && offsetof(RasmRhinoLine, to) == offsetof(ON_Line, to));
static_assert(SameLayout<RasmRhinoPlane, ON_Plane> && offsetof(RasmRhinoPlane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(RasmRhinoPlane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(RasmRhinoPlane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(RasmRhinoPlane, equation) == offsetof(ON_Plane, plane_equation));
static_assert(SameLayout<RasmRhinoCircle, ON_Circle> && offsetof(RasmRhinoCircle, radius) == offsetof(ON_Circle, radius));
static_assert(SameLayout<RasmRhinoArc, ON_Arc> && offsetof(RasmRhinoArc, angle) == sizeof(ON_Circle));
static_assert(SameLayout<RasmRhinoEllipse, ON_Ellipse> && offsetof(RasmRhinoEllipse, radius1) == offsetof(ON_Ellipse, radius)
              && offsetof(RasmRhinoEllipse, radius2) == offsetof(ON_Ellipse, radius) + sizeof(double));
static_assert(SameLayout<RasmRhinoSphere, ON_Sphere> && offsetof(RasmRhinoSphere, radius) == offsetof(ON_Sphere, radius));
static_assert(SameLayout<RasmRhinoCylinder, ON_Cylinder> && offsetof(RasmRhinoCylinder, height1) == offsetof(ON_Cylinder, height)
              && offsetof(RasmRhinoCylinder, height2) == offsetof(ON_Cylinder, height) + sizeof(double));
static_assert(SameLayout<RasmRhinoXform, ON_Xform> && offsetof(RasmRhinoXform, xform) == offsetof(ON_Xform, m_xform));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Refusal> { return present(CRhinoDoc::FromRuntimeSerialNumber(serial), Refusal::Missing); }

inline auto object_of(const RasmRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    return present(object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id)), Refusal::Missing);
}

inline auto identity_of(const CRhinoObject& object) -> RasmRhinoObject { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<RasmRhinoUuid>(object.ModelObjectId())}; }

// --- [ELEMENTS]

template <typename Element, std::ranges::sized_range Range, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity>
    requires std::convertible_to<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>, Element>
auto assign_range(ON_SimpleArray<Element>& array, const Range& range, Projection projection = {}) -> void {
    array.Empty();
    array.Reserve(static_cast<std::size_t>(std::ranges::size(range)));
    for (const auto& element : range) {
        array.Append(std::invoke(projection, element));
    }
}

template <std::ranges::sized_range Range, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity>
auto simple_array_of(const Range& range, Projection projection = {}) {
    ON_SimpleArray<std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>>> array;
    assign_range(array, range, projection);
    return array;
}

// --- [TEXT]

template <typename Unit, typename Code>
auto transcoded(Conversion<Unit, Code>& convert, std::type_identity_t<std::span<const Unit>> units) -> std::vector<Code> {
    const auto into = [&convert, units](std::span<Code> codes) {
        const ON_UnicodeErrorParameters& masked = ON_UnicodeErrorParameters::MaskErrors;
        return static_cast<std::size_t>(
            std::max(convert(0, units.data(), static_cast<int>(units.size()), codes.data(), static_cast<int>(codes.size()), nullptr, masked.m_error_mask, masked.m_error_code_point, nullptr), 0));
    };
    std::vector<Code> codes(into({}));
    codes.resize(into(codes));
    return codes;
}

inline auto utf16_of(const ON_wString& text) -> std::vector<std::uint16_t> {
    return transcoded(ON_ConvertUTF32ToUTF16, transcoded(ON_ConvertWideCharToUTF32, std::wstring_view{text.Array(), static_cast<std::size_t>(text.Length())}));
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
    return present(Derived::Cast(&object), Refusal::Mismatched);
}

inline auto adopt(std::unique_ptr<ON_Geometry> geometry) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry == nullptr ? std::unexpected{Refusal::Declined} : std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry != nullptr && std::invoke(modification, *geometry) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)} : std::unexpected{Refusal::Declined};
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

}
