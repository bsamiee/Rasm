#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <variant>

#include "scripting/handles.hpp"
#include "scripting/scripting.h"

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
static_assert(Mirrors<RasmRhinoXform, ON_Xform> && offsetof(RasmRhinoXform, m_xform) == offsetof(ON_Xform, m_xform));

// --- [MODELS] --------------------------------------------------------------------------

struct ClassIdentity {
    std::string name;
    ON_UUID id;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto plane_of(const RasmRhinoPlane& face) -> ON_Plane {
    ON_Plane plane;
    plane.origin = std::bit_cast<ON_3dPoint>(face.origin);
    plane.xaxis = std::bit_cast<ON_3dVector>(face.xaxis);
    plane.yaxis = std::bit_cast<ON_3dVector>(face.yaxis);
    plane.zaxis = std::bit_cast<ON_3dVector>(face.zaxis);
    plane.UpdateEquation();
    return plane;
}

inline auto line_of(const RasmRhinoLine& face) -> ON_Line { return ON_Line{std::bit_cast<ON_3dPoint>(face.from), std::bit_cast<ON_3dPoint>(face.to)}; }

inline auto circle_of(const RasmRhinoCircle& face) -> ON_Circle {
    ON_Circle circle;
    circle.plane = plane_of(face.plane);
    circle.radius = face.radius;
    return circle;
}

inline auto arc_of(const RasmRhinoArc& face) -> ON_Arc { return ON_Arc{circle_of({.plane = face.plane, .radius = face.radius}), std::bit_cast<ON_Interval>(face.angle)}; }

inline auto sphere_of(const RasmRhinoSphere& face) -> ON_Sphere {
    ON_Sphere sphere;
    sphere.plane = plane_of(face.plane);
    sphere.radius = face.radius;
    return sphere;
}

inline auto cylinder_of(const RasmRhinoCylinder& face) -> ON_Cylinder {
    ON_Cylinder cylinder;
    cylinder.circle = circle_of(face.circle);
    cylinder.height[0] = face.height1;
    cylinder.height[1] = face.height2;
    return cylinder;
}

inline auto color_of(RasmRhinoColor face) -> ON_Color {
    const auto channel = [argb = face.argb](std::uint32_t shift) { return static_cast<int>((argb >> shift) & 0xFFU); };
    return ON_Color{channel(16U), channel(8U), channel(0U), 255 - channel(24U)};
}

template <std::derived_from<ON_Object> Derived>
auto cast(const ON_Object& object) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    const Derived* const derived = Derived::Cast(&object);
    return derived == nullptr ? std::unexpected{Refusal::Mismatched} : std::expected<std::reference_wrapper<const Derived>, Refusal>{*derived};
}

inline auto constraint_of(const RasmRhinoConstraint& face) -> std::expected<Constraint, Refusal> {
    switch (face.kind) {
    case RasmRhinoConstraintKindNone:
        return Constraint{std::monostate{}};
    case RasmRhinoConstraintKindLine:
        return Constraint{line_of(face.geometry.line)};
    case RasmRhinoConstraintKindArc:
        return Constraint{arc_of(face.geometry.arc)};
    case RasmRhinoConstraintKindCircle:
        return Constraint{circle_of(face.geometry.circle)};
    case RasmRhinoConstraintKindPlane:
        return Constraint{plane_of(face.geometry.plane)};
    case RasmRhinoConstraintKindSphere:
        return Constraint{sphere_of(face.geometry.sphere)};
    case RasmRhinoConstraintKindCylinder:
        return Constraint{cylinder_of(face.geometry.cylinder)};
    case RasmRhinoConstraintKindCurve:
        return cast<ON_Curve>(*static_cast<const ON_Geometry*>(face.geometry.curve)).and_then([](const ON_Curve& curve) -> std::expected<Constraint, Refusal> {
            std::shared_ptr<const ON_Curve> copy{curve.DuplicateCurve()};
            return copy ? std::expected<Constraint, Refusal>{std::move(copy)} : std::unexpected{Refusal::Declined};
        });
    }
    return std::unexpected{Refusal::Invalid};
}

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
