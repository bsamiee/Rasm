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

template <typename Interface, typename Sdk>
concept SameLayout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(SameLayout<RasmRhinoUuid, ON_UUID> && offsetof(RasmRhinoUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(RasmRhinoUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(RasmRhinoUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(SameLayout<RasmRhinoPoint, ON_3dPoint> && offsetof(RasmRhinoPoint, y) == offsetof(ON_3dPoint, y) && offsetof(RasmRhinoPoint, z) == offsetof(ON_3dPoint, z));
static_assert(SameLayout<RasmRhinoVector, ON_3dVector> && offsetof(RasmRhinoVector, y) == offsetof(ON_3dVector, y) && offsetof(RasmRhinoVector, z) == offsetof(ON_3dVector, z));
static_assert(SameLayout<RasmRhinoVector2d, ON_2dVector> && offsetof(RasmRhinoVector2d, y) == offsetof(ON_2dVector, y));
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

template <std::ranges::sized_range Range,
          std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity,
          typename Element = std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>>>
auto simple_array_of(const Range& range, Projection projection = {}) -> ON_SimpleArray<Element> {
    ON_SimpleArray<Element> array;
    assign_range(array, range, projection);
    return array;
}

// --- [TEXT]

template <typename Unit, typename Code>
auto transcoded(int (&convert)(int, const Unit*, int, Code*, int, unsigned int*, unsigned int, ON__UINT32, const Unit**), std::type_identity_t<std::span<const Unit>> units) -> std::vector<Code> {
    const auto into = [&convert, units, &masked = ON_UnicodeErrorParameters::MaskErrors](std::span<Code> codes) {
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

// --- [SCALARS]

inline auto valid(double value) noexcept -> std::expected<double, Refusal> { return ON_IsValid(value) ? std::expected<double, Refusal>{value} : std::unexpected{Refusal::Invalid}; }

inline auto positive(double value) noexcept -> std::expected<double, Refusal> {
    return valid(value).and_then([](double held) { return ON_IsValidPositiveNumber(held) ? std::expected<double, Refusal>{held} : std::unexpected{Refusal::OutOfRange}; });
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
auto cast(const ON_Object& object [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    return present(Derived::Cast(&object), Refusal::Mismatched);
}

template <std::derived_from<ON_Geometry> Derived>
auto geometry_of(const void* lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    return cast<Derived>(*static_cast<const ON_Geometry*>(lent));
}

inline auto adopt(std::unique_ptr<ON_Geometry> geometry) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry == nullptr ? std::unexpected{Refusal::Declined} : std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry != nullptr && std::invoke(modification, *geometry) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)} : std::unexpected{Refusal::Declined};
}

inline auto point_of(const RasmRhinoPoint& point) -> std::expected<ON_3dPoint, Refusal> { return check(std::bit_cast<ON_3dPoint>(point)); }

inline auto points_of(std::span<const RasmRhinoPoint> points) -> std::expected<std::vector<ON_3dPoint>, Refusal> { return decode_each(points, point_of); }

inline auto plane_of(const RasmRhinoPlane& plane) -> std::expected<ON_Plane, Refusal> {
    ON_Plane decoded;
    decoded.origin = std::bit_cast<ON_3dPoint>(plane.origin);
    decoded.xaxis = std::bit_cast<ON_3dVector>(plane.xaxis);
    decoded.yaxis = std::bit_cast<ON_3dVector>(plane.yaxis);
    decoded.zaxis = std::bit_cast<ON_3dVector>(plane.zaxis);
    return decoded.UpdateEquation() && decoded.IsValid() ? std::expected<ON_Plane, Refusal>{decoded} : std::unexpected{Refusal::Invalid};
}

inline auto line_of(const RasmRhinoLine& line) -> std::expected<ON_Line, Refusal> { return check(ON_Line{std::bit_cast<ON_3dPoint>(line.from), std::bit_cast<ON_3dPoint>(line.to)}); }

template <typename Shape, typename Radial>
    requires requires(Shape& shape, const Radial& radial) {
        plane_of(radial.plane);
        shape.plane = ON_Plane{};
        shape.radius = radial.radius;
    }
auto radial_of(const Radial& radial) -> std::expected<Shape, Refusal> {
    return plane_of(radial.plane).and_then([radius = radial.radius](const ON_Plane& plane) {
        Shape shape;
        shape.plane = plane;
        shape.radius = radius;
        return check(shape);
    });
}

inline auto circle_of(const RasmRhinoCircle& circle) -> std::expected<ON_Circle, Refusal> { return radial_of<ON_Circle>(circle); }

inline auto arc_of(const RasmRhinoArc& arc) -> std::expected<ON_Arc, Refusal> {
    return radial_of<ON_Circle>(arc).and_then([angle = std::bit_cast<ON_Interval>(arc.angle)](const ON_Circle& circle) { return check(ON_Arc{circle, angle}); });
}

inline auto sphere_of(const RasmRhinoSphere& sphere) -> std::expected<ON_Sphere, Refusal> { return radial_of<ON_Sphere>(sphere); }

inline auto cylinder_of(const RasmRhinoCylinder& cylinder) -> std::expected<ON_Cylinder, Refusal> {
    return circle_of(cylinder.circle).and_then([&cylinder](const ON_Circle& circle) {
        ON_Cylinder decoded;
        decoded.circle = circle;
        decoded.height[0] = cylinder.height1;
        decoded.height[1] = cylinder.height2;
        return check(decoded);
    });
}

inline auto color_of(RasmRhinoColor color) -> ON_Color {
    const auto channel = [argb = color.argb](std::uint32_t shift) { return static_cast<int>((argb >> shift) & 0xFFU); };
    return ON_Color{channel(16U), channel(8U), channel(0U), 255 - channel(24U)};
}

}
