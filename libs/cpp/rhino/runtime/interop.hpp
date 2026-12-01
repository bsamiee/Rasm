#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "runtime/handles.hpp"
#include "runtime/runtime.h"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Face, typename Sdk>
concept Mirrors = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face>;

using Constraint = std::variant<std::monostate, ON_Line, ON_Arc, ON_Circle, ON_Plane, ON_Sphere, ON_Cylinder, std::shared_ptr<const ON_Curve>>;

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

// --- [MODELS] --------------------------------------------------------------------------

struct ClassIdentity {
    std::string name;
    ON_UUID id;
};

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

// --- [ELEMENTS]

template <typename Element>
auto elements_of(const Element* _Nullable first, std::size_t count) noexcept -> std::expected<std::span<const Element>, Refusal> {
    if (count != 0 && first == nullptr) {
        return std::unexpected{Refusal::Invalid};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<const Element>{first, count};
#pragma clang unsafe_buffer_usage end
}

template <typename Element, std::invocable<const Element&> Decode>
auto decode_each(std::span<const Element> elements, Decode decode) {
    using Value = std::invoke_result_t<Decode&, const Element&>::value_type;
    std::vector<Value> values;
    values.reserve(elements.size());
    return std::ranges::fold_left(elements, std::expected<std::vector<Value>, Refusal>{std::move(values)}, [&decode](std::expected<std::vector<Value>, Refusal> decoded, const Element& element) {
        return std::move(decoded).and_then([&decode, &element](std::vector<Value> held) {
            return std::invoke(decode, element).transform([&held](Value value) {
                held.push_back(std::move(value));
                return std::move(held);
            });
        });
    });
}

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

// --- [ENUMERATIONS]

template <auto False, auto True>
    requires std::is_enum_v<decltype(False)> && std::same_as<decltype(False), decltype(True)>
constexpr auto boolean_of(decltype(False) value) noexcept -> std::expected<bool, Refusal> {
    return value == False ? std::expected<bool, Refusal>{false} : value == True ? std::expected<bool, Refusal>{true} : std::unexpected{Refusal::Invalid};
}

template <auto... Flags>
    requires(sizeof...(Flags) != 0 && std::is_enum_v<decltype(Flags...[0])> && (std::same_as<decltype(Flags), decltype(Flags...[0])> && ...))
constexpr auto flag_set_of(std::underlying_type_t<decltype(Flags...[0])> mask) noexcept -> std::expected<std::underlying_type_t<decltype(Flags...[0])>, Refusal> {
    return (mask & ~(std::to_underlying(Flags) | ...)) == 0U ? std::expected<std::underlying_type_t<decltype(Flags...[0])>, Refusal>{mask} : std::unexpected{Refusal::Invalid};
}

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto has_flag(std::type_identity_t<std::underlying_type_t<Flags>> mask, Flags flag) noexcept -> bool {
    return (mask & std::to_underlying(flag)) != std::underlying_type_t<Flags>{};
}

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto flag_of(bool set, Flags flag) noexcept -> std::underlying_type_t<Flags> {
    return set ? std::to_underlying(flag) : std::underlying_type_t<Flags>{};
}

// --- [SCALARS]

inline auto positive(double value) noexcept -> std::expected<double, Refusal> {
    return !std::isfinite(value) ? std::unexpected{Refusal::Invalid} : value <= 0.0 ? std::unexpected{Refusal::Outside} : std::expected<double, Refusal>{value};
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
        return cast<ON_Curve>(*static_cast<const ON_Geometry*>(face.geometry.curve)).and_then([](const ON_Curve& curve) -> std::expected<Constraint, Refusal> {
            if (!curve.IsValid()) {
                return std::unexpected{Refusal::Invalid};
            }
            std::shared_ptr<const ON_Curve> copy{curve.DuplicateCurve()};
            return copy ? std::expected<Constraint, Refusal>{std::move(copy)} : std::unexpected{Refusal::Declined};
        });
    }
    return std::unexpected{Refusal::Invalid};
}

inline auto points_of(std::span<const RasmRhinoPoint> points) -> std::expected<std::vector<ON_3dPoint>, Refusal> {
    return decode_each(points, [](const RasmRhinoPoint& point) { return check(std::bit_cast<ON_3dPoint>(point)); });
}

// --- [IDENTITY]

inline auto class_identity(const ON_UUID& product, std::string_view name) -> ClassIdentity {
    const auto network_order = [](ON_UUID id) noexcept {
        if constexpr (std::endian::native == std::endian::little) {
            id.Data1 = std::byteswap(id.Data1);
            id.Data2 = std::byteswap(id.Data2);
            id.Data3 = std::byteswap(id.Data3);
        }
        return id;
    };
    const auto space = std::bit_cast<std::array<std::byte, sizeof(ON_UUID)>>(network_order(product));
    ON_SHA1 digest;
    digest.AccumulateBytes(space.data(), space.size());
    digest.AccumulateBytes(name.data(), name.size());
    const ON_SHA1_Hash hash = digest.Hash();
    const auto named = [&hash] {
        std::array<std::uint8_t, sizeof(ON_UUID)> bytes{};
        std::ranges::copy(std::span{hash.m_digest}.first<sizeof(ON_UUID)>(), bytes.begin());
        bytes[6] = static_cast<std::uint8_t>((bytes[6] & 0x0FU) | 0x50U);
        bytes[8] = static_cast<std::uint8_t>((bytes[8] & 0x3FU) | 0x80U);
        return bytes;
    }();
    ON_String product_text;
    return {.name = std::format("{} {}", name, std::string_view{ON_UuidToString(product, product_text)}), .id = network_order(std::bit_cast<ON_UUID>(named))};
}

}
