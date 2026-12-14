#pragma once

#include <pthread.h>

#include <algorithm>
#include <array>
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

#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Interface, typename Sdk>
concept Same_layout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

class Object_cursor {
public:
    using difference_type = std::ptrdiff_t;
    using value_type = CRhinoObject;

    explicit Object_cursor(CRhinoObjectIterator& source [[clang::lifetimebound]])
        : source_{source}, current_{source.First()} {}

    auto operator*() const noexcept -> const CRhinoObject& { return *current_; }

    auto operator++() -> Object_cursor& {
        current_ = source_.get().Next();
        return *this;
    }

    auto operator++(int) -> void { ++*this; }

    friend auto operator==(const Object_cursor& cursor, std::default_sentinel_t) noexcept -> bool { return cursor.current_ == nullptr; }

private:
    std::reference_wrapper<CRhinoObjectIterator> source_;
    const CRhinoObject* _Nullable current_;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(Same_layout<rasm_rhino_uuid, ON_UUID> && offsetof(rasm_rhino_uuid, data2) == offsetof(ON_UUID, Data2) && offsetof(rasm_rhino_uuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(rasm_rhino_uuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Same_layout<rasm_rhino_point, ON_3dPoint> && offsetof(rasm_rhino_point, y) == offsetof(ON_3dPoint, y) && offsetof(rasm_rhino_point, z) == offsetof(ON_3dPoint, z));
static_assert(Same_layout<rasm_rhino_vector, ON_3dVector> && offsetof(rasm_rhino_vector, y) == offsetof(ON_3dVector, y) && offsetof(rasm_rhino_vector, z) == offsetof(ON_3dVector, z));
static_assert(Same_layout<rasm_rhino_vector2d, ON_2dVector> && offsetof(rasm_rhino_vector2d, y) == offsetof(ON_2dVector, y));
static_assert(Same_layout<rasm_rhino_interval, ON_Interval> && offsetof(rasm_rhino_interval, t1) == offsetof(ON_Interval, m_t) + sizeof(double));
static_assert(Same_layout<rasm_rhino_bounding_box, ON_BoundingBox> && offsetof(rasm_rhino_bounding_box, max) == offsetof(ON_BoundingBox, m_max));
static_assert(Same_layout<rasm_rhino_line, ON_Line> && offsetof(rasm_rhino_line, to) == offsetof(ON_Line, to));
static_assert(Same_layout<rasm_rhino_plane, ON_Plane> && offsetof(rasm_rhino_plane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(rasm_rhino_plane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(rasm_rhino_plane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(rasm_rhino_plane, equation) == offsetof(ON_Plane, plane_equation));
static_assert(Same_layout<rasm_rhino_circle, ON_Circle> && offsetof(rasm_rhino_circle, radius) == offsetof(ON_Circle, radius));
static_assert(Same_layout<rasm_rhino_arc, ON_Arc> && offsetof(rasm_rhino_arc, angle) == sizeof(ON_Circle));
static_assert(Same_layout<rasm_rhino_ellipse, ON_Ellipse> && offsetof(rasm_rhino_ellipse, radius1) == offsetof(ON_Ellipse, radius)
              && offsetof(rasm_rhino_ellipse, radius2) == offsetof(ON_Ellipse, radius) + sizeof(double));
static_assert(Same_layout<rasm_rhino_sphere, ON_Sphere> && offsetof(rasm_rhino_sphere, radius) == offsetof(ON_Sphere, radius));
static_assert(Same_layout<rasm_rhino_cylinder, ON_Cylinder> && offsetof(rasm_rhino_cylinder, height1) == offsetof(ON_Cylinder, height)
              && offsetof(rasm_rhino_cylinder, height2) == offsetof(ON_Cylinder, height) + sizeof(double));
static_assert(Same_layout<rasm_rhino_xform, ON_Xform> && offsetof(rasm_rhino_xform, xform) == offsetof(ON_Xform, m_xform));

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto on_rhino_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

// --- [DOCUMENTS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Refusal> { return present(CRhinoDoc::FromRuntimeSerialNumber(serial), Refusal::missing); }

inline auto view_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoView>, Refusal> { return present(CRhinoView::FromRuntimeSerialNumber(serial), Refusal::missing); }

inline auto object_of(const rasm_rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    return present(object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id)), Refusal::missing);
}

inline auto identity_of(const CRhinoObject& object) -> rasm_rhino_object { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rasm_rhino_uuid>(object.ModelObjectId())}; }

inline auto objects_in(CRhinoObjectIterator& source [[clang::lifetimebound]]) -> std::ranges::subrange<Object_cursor, std::default_sentinel_t> {
    return {Object_cursor{source}, std::default_sentinel};
}

inline constexpr auto uuid_less = [](const ON_UUID& left, const ON_UUID& right) static noexcept {
    return std::bit_cast<std::array<std::uint64_t, 2>>(left) < std::bit_cast<std::array<std::uint64_t, 2>>(right);
};

// --- [ELEMENTS]

template <typename Element, std::ranges::sized_range Range, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity>
    requires std::convertible_to<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>, Element>
auto assign_range(ON_SimpleArray<Element>& array, const Range& range, Projection projection = {}) -> std::expected<void, Refusal> {
    const auto count = static_cast<std::size_t>(std::ranges::size(range));
    return require(std::in_range<int>(count) && (count == 0U || array.Reserve(count) != nullptr), Refusal::out_of_memory).transform([&] {
        array.SetCount(static_cast<int>(count));
        std::ranges::transform(range, array.Array(), projection);
    });
}

template <std::ranges::sized_range Range,
    std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity,
    typename Element = std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>>>
auto simple_array_of(const Range& range, Projection projection = {}) -> std::expected<ON_SimpleArray<Element>, Refusal> {
    ON_SimpleArray<Element> array;
    return assign_range(array, range, projection).transform([&] { return std::move(array); });
}

// --- [TEXT]

template <typename Unit, typename Code>
auto transcode(
    int (&convert)(int, const Unit* _Null_unspecified, int, Code* _Null_unspecified, int, unsigned int* _Null_unspecified, unsigned int, ON__UINT32, const Unit* _Null_unspecified* _Null_unspecified),
    std::type_identity_t<std::span<const Unit>> units,
    std::type_identity_t<std::span<Code>> codes) -> std::span<Code> {
    const auto& [_, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
    return codes.first(
        static_cast<std::size_t>(std::max(convert(0, units.data(), static_cast<int>(units.size()), codes.data(), static_cast<int>(codes.size()), nullptr, mask, replacement, nullptr), 0)));
}

template <std::size_t Expansion, typename Unit, typename Code>
auto transcoded(
    int (&convert)(int, const Unit* _Null_unspecified, int, Code* _Null_unspecified, int, unsigned int* _Null_unspecified, unsigned int, ON__UINT32, const Unit* _Null_unspecified* _Null_unspecified),
    std::type_identity_t<std::span<const Unit>> units) -> std::vector<Code> {
    std::vector<Code> codes(units.size() * Expansion);
    codes.resize(transcode(convert, units, codes).size());
    return codes;
}

inline auto utf16_of(const ON_wString& text) -> std::vector<std::uint16_t> {
    return transcoded<2U>(ON_ConvertUTF32ToUTF16, transcoded<1U>(ON_ConvertWideCharToUTF32, std::wstring_view{text.Array(), static_cast<std::size_t>(text.Length())}));
}

// --- [PIXELS]

inline auto pixel_rows(CRhinoDib& dib [[clang::lifetimebound]]) {
    return require(dib.IncreaseColorDepth(32) && dib.IsAllocated(), Refusal::declined).transform([&dib] {
        const std::size_t scan{dib.ScanWidth()};
        const auto height = static_cast<std::size_t>(dib.Height());
        const auto bytes = std::views::counted(dib.FindDIBBits(), static_cast<std::ptrdiff_t>(scan * height));
        return std::views::indices(height) | std::views::transform([bytes, scan, height, width = static_cast<std::size_t>(dib.Width()) * sizeof(std::uint32_t)](std::size_t row) {
            return bytes.subspan((height - 1U - row) * scan, width);
        });
    });
}

// --- [SCALARS]

inline auto valid(double value) noexcept -> std::expected<double, Refusal> {
    return value > ON_UNSET_VALUE && value < ON_UNSET_POSITIVE_VALUE ? std::expected<double, Refusal>{value} : std::unexpected{Refusal::invalid};
}

inline auto positive(double value) noexcept -> std::expected<double, Refusal> {
    return valid(value).and_then([](double held) static { return held > 0.0 ? std::expected<double, Refusal>{held} : std::unexpected{Refusal::out_of_range}; });
}

// --- [GEOMETRY]

template <typename Geometry>
    requires requires(const Geometry& geometry) {
        { geometry.IsValid() } -> std::convertible_to<bool>;
    }
auto check(const Geometry& geometry) -> std::expected<Geometry, Refusal> {
    return geometry.IsValid() ? std::expected<Geometry, Refusal>{geometry} : std::unexpected{Refusal::invalid};
}

template <std::derived_from<ON_Object> Derived>
auto cast(const ON_Object& object [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    return present(Derived::Cast(&object), Refusal::mismatched);
}

template <std::derived_from<ON_Geometry> Derived>
auto geometry_of(const void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    return present(static_cast<const ON_Geometry*>(lent), Refusal::invalid).and_then([](const ON_Geometry& geometry) { return cast<Derived>(geometry); });
}

inline auto adopt(std::unique_ptr<ON_Geometry> geometry) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry == nullptr ? std::unexpected{Refusal::declined} : std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry != nullptr && std::invoke(modification, *geometry) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)} : std::unexpected{Refusal::declined};
}

inline auto point_of(const rasm_rhino_point& point) -> std::expected<ON_3dPoint, Refusal> { return check(std::bit_cast<ON_3dPoint>(point)); }

inline auto points_of(std::span<const rasm_rhino_point> points) -> std::expected<std::vector<ON_3dPoint>, Refusal> { return decode_each(points, point_of); }

inline auto plane_of(const rasm_rhino_plane& plane) -> std::expected<ON_Plane, Refusal> {
    ON_Plane decoded;
    decoded.origin = std::bit_cast<ON_3dPoint>(plane.origin);
    decoded.xaxis = std::bit_cast<ON_3dVector>(plane.xaxis);
    decoded.yaxis = std::bit_cast<ON_3dVector>(plane.yaxis);
    decoded.zaxis = std::bit_cast<ON_3dVector>(plane.zaxis);
    return decoded.UpdateEquation() && decoded.IsValid() ? std::expected<ON_Plane, Refusal>{decoded} : std::unexpected{Refusal::invalid};
}

inline auto line_of(const rasm_rhino_line& line) -> std::expected<ON_Line, Refusal> { return check(ON_Line{std::bit_cast<ON_3dPoint>(line.from), std::bit_cast<ON_3dPoint>(line.to)}); }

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

inline auto circle_of(const rasm_rhino_circle& circle) -> std::expected<ON_Circle, Refusal> { return radial_of<ON_Circle>(circle); }

inline auto arc_of(const rasm_rhino_arc& arc) -> std::expected<ON_Arc, Refusal> {
    return radial_of<ON_Circle>(arc).and_then([angle = std::bit_cast<ON_Interval>(arc.angle)](const ON_Circle& circle) {
        ON_Arc decoded;
        return decoded.Create(circle, angle) ? std::expected<ON_Arc, Refusal>{decoded} : std::unexpected{Refusal::invalid};
    });
}

inline auto sphere_of(const rasm_rhino_sphere& sphere) -> std::expected<ON_Sphere, Refusal> { return radial_of<ON_Sphere>(sphere); }

inline auto cylinder_of(const rasm_rhino_cylinder& cylinder) -> std::expected<ON_Cylinder, Refusal> {
    return circle_of(cylinder.circle).and_then([&cylinder](const ON_Circle& circle) {
        const ON_Interval heights{cylinder.height1, cylinder.height2};
        return require(heights.IsValid() && !heights.IsDecreasing(), Refusal::invalid).and_then([&] {
            ON_Cylinder decoded;
            decoded.circle = circle;
            decoded.height[0] = cylinder.height1;
            decoded.height[1] = cylinder.height2;
            return check(decoded);
        });
    });
}

inline auto color_of(rasm_rhino_color color) -> ON_Color { return ON_Color{std::rotr(std::byteswap(color.argb ^ 0xFF000000U), 8)}; }

inline auto argb_of(const ON_Color& color) -> std::uint32_t { return std::byteswap(std::rotl(static_cast<unsigned int>(color), 8)) ^ 0xFF000000U; }

}
