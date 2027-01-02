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
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"

#include "arguments.hxx"
#include "boundary.hxx"
#include "buffers.h"
#include "errors.hxx"
#include "geometry.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(Same_layout<rhino_point, ON_3dPoint> && offsetof(rhino_point, y) == offsetof(ON_3dPoint, y) && offsetof(rhino_point, z) == offsetof(ON_3dPoint, z));
static_assert(Same_layout<rhino_vector, ON_3dVector> && offsetof(rhino_vector, y) == offsetof(ON_3dVector, y) && offsetof(rhino_vector, z) == offsetof(ON_3dVector, z));
static_assert(Same_layout<rhino_point2d, ON_2dPoint> && offsetof(rhino_point2d, y) == offsetof(ON_2dPoint, y));
static_assert(Same_layout<rhino_vector2d, ON_2dVector> && offsetof(rhino_vector2d, y) == offsetof(ON_2dVector, y));
static_assert(Same_layout<rhino_interval, ON_Interval> && offsetof(rhino_interval, t1) == offsetof(ON_Interval, m_t) + sizeof(double));
static_assert(Same_layout<rhino_bounding_box, ON_BoundingBox> && offsetof(rhino_bounding_box, max) == offsetof(ON_BoundingBox, m_max));
static_assert(Same_layout<rhino_line, ON_Line> && offsetof(rhino_line, to) == offsetof(ON_Line, to));
static_assert(Same_layout<rhino_plane, ON_Plane> && offsetof(rhino_plane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(rhino_plane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(rhino_plane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(rhino_plane, equation) == offsetof(ON_Plane, plane_equation));
static_assert(Same_layout<rhino_xform, ON_Xform> && offsetof(rhino_xform, xform) == offsetof(ON_Xform, m_xform));
static_assert(Same_layout<rhino_circle, ON_Circle> && offsetof(rhino_circle, radius) == offsetof(ON_Circle, radius));
static_assert(Same_layout<rhino_arc, ON_Arc> && offsetof(rhino_arc, angle_radians) == sizeof(ON_Circle));
static_assert(Same_layout<rhino_sphere, ON_Sphere> && offsetof(rhino_sphere, radius) == offsetof(ON_Sphere, radius));
static_assert(Same_layout<rhino_cylinder, ON_Cylinder> && offsetof(rhino_cylinder, height1) == offsetof(ON_Cylinder, height)
              && offsetof(rhino_cylinder, height2) == offsetof(ON_Cylinder, height) + sizeof(double));

class Cancellation {
public:
    explicit Cancellation(rhino_cancellation asked) noexcept
        : asked_{asked} {
        terminator_.SetTerminationQueryCallbackFunction([](ON__UINT_PTR context) static noexcept { return std::bit_cast<const Cancellation*>(context)->poll(); }, std::bit_cast<ON__UINT_PTR>(this));
    }

    Cancellation(Cancellation&&) = delete("ON_Terminator holds this address as its callback context");
    auto operator=(Cancellation&&) -> Cancellation& = delete("ON_Terminator holds this address as its callback context");

    template <std::invocable<ON_Terminator*> Call>
    auto run(Call call) -> std::invoke_result_t<Call&, ON_Terminator*> {
        const auto active = [this] { return data::outcomes::require(!requested(), Rhino_error::declined); };
        return active().and_then([&] { return std::invoke(call, asked_.requested == nullptr ? nullptr : &terminator_); }).and_then([&](auto&&... made) {
            return active().transform([&] { return (std::forward<decltype(made)>(made), ...); });
        });
    }

    auto requested() noexcept -> bool {
        const bool stopped = ON_Terminator::TerminationRequestedExpert(&terminator_, 0U);
        const bool requested = !stopped && asked_.requested != nullptr && poll();
        ON_Terminator::RequestTermination(requested ? &terminator_ : nullptr);
        return stopped || requested;
    }

private:
    auto poll() const noexcept -> bool {
        return contain(true, [this] { return asked_.requested(asked_.context); });
    }

    rhino_cancellation asked_;
    ON_Terminator terminator_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

template <typename Element, std::ranges::sized_range Range, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity>
    requires std::convertible_to<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>, Element>
auto assign_range(ON_SimpleArray<Element>& array, const Range& range, Projection projection = {}) -> std::expected<void, Rhino_error> {
    return bounded_count<int>(std::ranges::size(range)).and_then([&](int count) {
        auto* const destination = array.Reserve(static_cast<std::size_t>(count));
        return data::outcomes::require(array.Capacity() >= count, Rhino_error::out_of_memory).transform([&] {
            std::ranges::transform(range, destination, projection);
            array.SetCount(count);
        });
    });
}

template <std::ranges::sized_range Range,
    std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity,
    typename Element = std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>>>
    requires(!data::outcomes::Outcome<Element>)
auto simple_array_of(const Range& range, Projection projection = {}) -> std::expected<ON_SimpleArray<Element>, Rhino_error> {
    ON_SimpleArray<Element> array;
    return assign_range(array, range, projection).transform([&] { return std::move(array); });
}

template <std::ranges::sized_range Range,
    typename Decode,
    typename Place = data::outcomes::Unplaced,
    data::outcomes::Outcome Result = std::invoke_result_t<Decode&, std::ranges::range_reference_t<const Range>>>
auto simple_array_of(const Range& range, Decode decode, Place place = {}) -> std::expected<ON_SimpleArray<typename Result::value_type>, Rhino_error> {
    return bounded_count<int>(std::ranges::size(range)).and_then([&](int count) {
        ON_SimpleArray<typename Result::value_type> array{static_cast<std::size_t>(count)};
        const auto append = [&](auto&& row) { return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&](const auto& item) { array.Append(item); }); };
        return data::outcomes::require(array.Capacity() >= count, Rhino_error::out_of_memory).and_then([&] { return data::outcomes::each(range, append, std::move(place)); }).transform([&] {
            return std::move(array);
        });
    });
}

// --- [CHECKS]

inline auto valid(double value) noexcept -> std::expected<double, Rhino_error> { return ON_IsValid(value) ? std::expected<double, Rhino_error>{value} : std::unexpected{Rhino_error::invalid}; }

inline auto nonnegative(double value) noexcept -> std::expected<double, Rhino_error> {
    return valid(value).and_then([](double held) static { return held >= 0.0 ? std::expected<double, Rhino_error>{held} : std::unexpected{Rhino_error::out_of_range}; });
}

inline auto positive(double value) noexcept -> std::expected<double, Rhino_error> {
    return valid(value).and_then([](double held) static { return held > 0.0 ? std::expected<double, Rhino_error>{held} : std::unexpected{Rhino_error::out_of_range}; });
}

template <typename Geometry>
    requires requires(const Geometry& geometry) {
        { geometry.IsValid() } -> std::convertible_to<bool>;
    }
auto check(const Geometry& geometry) -> std::expected<Geometry, Rhino_error> {
    return geometry.IsValid() ? std::expected<Geometry, Rhino_error>{geometry} : std::unexpected{Rhino_error::invalid};
}

// --- [RECORDS]

inline auto point_of(const rhino_point& point) -> std::expected<ON_3dPoint, Rhino_error> { return check(std::bit_cast<ON_3dPoint>(point)); }

inline auto bounding_box_of(const rhino_bounding_box& box) -> std::expected<ON_BoundingBox, Rhino_error> { return check(std::bit_cast<ON_BoundingBox>(box)); }

inline auto line_of(const rhino_line& line) -> std::expected<ON_Line, Rhino_error> { return check(ON_Line{std::bit_cast<ON_3dPoint>(line.from), std::bit_cast<ON_3dPoint>(line.to)}); }

inline auto plane_of(const rhino_plane& plane) -> std::expected<ON_Plane, Rhino_error> {
    ON_Plane decoded;
    decoded.origin = std::bit_cast<ON_3dPoint>(plane.origin);
    decoded.xaxis = std::bit_cast<ON_3dVector>(plane.xaxis);
    decoded.yaxis = std::bit_cast<ON_3dVector>(plane.yaxis);
    decoded.zaxis = std::bit_cast<ON_3dVector>(plane.zaxis);
    return decoded.UpdateEquation() && decoded.IsValid() ? std::expected<ON_Plane, Rhino_error>{decoded} : std::unexpected{Rhino_error::invalid};
}

inline auto circle_of(const rhino_plane& plane, double radius) -> std::expected<ON_Circle, Rhino_error> {
    return plane_of(plane).and_then([radius](const ON_Plane& decoded) { return check(ON_Circle{decoded, radius}); });
}

inline auto circle_of(const rhino_circle& circle) -> std::expected<ON_Circle, Rhino_error> { return circle_of(circle.plane, circle.radius); }

inline auto arc_of(const rhino_arc& arc) -> std::expected<ON_Arc, Rhino_error> {
    return circle_of(arc.plane, arc.radius).and_then([angle = std::bit_cast<ON_Interval>(arc.angle_radians)](const ON_Circle& circle) {
        return data::outcomes::filled(ON_Arc{}, Rhino_error::invalid, [&](ON_Arc& decoded) { return decoded.Create(circle, angle); });
    });
}

inline auto sphere_of(const rhino_sphere& sphere) -> std::expected<ON_Sphere, Rhino_error> {
    return plane_of(sphere.plane).and_then([radius = sphere.radius](const ON_Plane& plane) {
        ON_Sphere decoded;
        decoded.plane = plane;
        decoded.radius = radius;
        return check(decoded);
    });
}

inline auto cylinder_of(const rhino_cylinder& cylinder) -> std::expected<ON_Cylinder, Rhino_error> {
    return circle_of(cylinder.circle).and_then([&cylinder](const ON_Circle& circle) {
        const ON_Interval heights{cylinder.height1, cylinder.height2};
        return data::outcomes::require(heights.IsValid() && !heights.IsDecreasing(), Rhino_error::invalid).and_then([&] {
            ON_Cylinder decoded{circle};
            decoded.height[0] = cylinder.height1;
            decoded.height[1] = cylinder.height2;
            return check(decoded);
        });
    });
}

inline auto line_record(const ON_Line& line) -> rhino_line { return {.from = std::bit_cast<rhino_point>(line.from), .to = std::bit_cast<rhino_point>(line.to)}; }

inline auto plane_record(const ON_Plane& plane) -> rhino_plane {
    const auto& equation = plane.plane_equation;
    return rhino_plane{
        .origin = std::bit_cast<rhino_point>(plane.origin),
        .xaxis = std::bit_cast<rhino_vector>(plane.xaxis),
        .yaxis = std::bit_cast<rhino_vector>(plane.yaxis),
        .zaxis = std::bit_cast<rhino_vector>(plane.zaxis),
        .equation = {equation.x, equation.y, equation.z, equation.d}
    };
}

inline auto circle_record(const ON_Circle& circle) -> rhino_circle { return {.plane = plane_record(circle.plane), .radius = circle.radius}; }

inline auto arc_record(const ON_Arc& arc) -> rhino_arc { return {.plane = plane_record(arc.plane), .radius = arc.radius, .angle_radians = std::bit_cast<rhino_interval>(arc.DomainRadians())}; }

// --- [OBJECTS]

template <std::derived_from<ON_Object>... Types, typename Visit, data::outcomes::Outcome Result = std::invoke_result_t<const Visit&, const Types...[0]&>>
auto visit_object(const ON_Object& source, const Visit& visit, Rhino_error unmatched = Rhino_error::unsupported) -> Result {
    const data::outcomes::Overloaded match{
        [unmatched] -> Result { return std::unexpected{unmatched}; },
        [&source, &visit]<typename Type>(this const auto& self, std::type_identity<Type>, auto... rest) -> Result {
            const auto* const object = Type::Cast(&source);
            return object != nullptr ? std::invoke(visit, *object) : self(rest...);
        }
    };
    return match(std::type_identity<Types>{}...);
}

template <std::derived_from<ON_Object> Derived>
auto as(const ON_Object& object [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Rhino_error> {
    return data::outcomes::present(Derived::Cast(&object), Rhino_error::mismatched);
}

template <std::derived_from<ON_Object> Derived>
auto as(const ON_Object* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Rhino_error> {
    return data::outcomes::present(Derived::Cast(lent), lent ? Rhino_error::mismatched : Rhino_error::invalid);
}

template <std::derived_from<ON_Geometry> Geometry>
auto adopt(std::unique_ptr<Geometry> geometry, Rhino_error refusal = Rhino_error::declined) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return geometry == nullptr ? std::unexpected{refusal} : std::expected<std::unique_ptr<ON_Geometry>, Rhino_error>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
    requires(!data::outcomes::Outcome<std::invoke_result_t<Modify&, Geometry&>>)
auto modify(std::unique_ptr<Geometry> geometry, Modify modification, Rhino_error refusal = Rhino_error::declined) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return data::outcomes::require(geometry && std::invoke(modification, *geometry), refusal).transform([&] { return std::unique_ptr<ON_Geometry>{std::move(geometry)}; });
}

template <std::derived_from<ON_Geometry> Geometry, std::invocable<Geometry&> Modify>
    requires std::same_as<std::invoke_result_t<Modify&, Geometry&>, std::expected<void, Rhino_error>>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return data::outcomes::present(geometry.get(), Rhino_error::out_of_memory).and_then([&](Geometry& held) { return std::invoke(modification, held); }).transform([&geometry] {
        return std::unique_ptr<ON_Geometry>{std::move(geometry)};
    });
}

inline auto light_list_of(const auto& source [[clang::lifetimebound]]) {
    return bounded_count<int>(source.light_count).and_then([&](int) { return elements_of(source.lights, source.light_count); }).and_then([&](auto lights) {
        return data::outcomes::require(!std::ranges::contains(lights, nullptr), Rhino_error::invalid).transform([&] {
            const auto decoded = lights | std::views::transform([](const ON_Light* light) static -> const ON_Light& { return *light; });
            return source.lights != nullptr ? std::optional{decoded} : std::nullopt;
        });
    });
}

// --- [ARCHIVES]

template <std::derived_from<ON_Object> Object>
auto archived(const rhino_archive& archive) -> std::expected<std::unique_ptr<Object>, Rhino_error> {
    return data::outcomes::require(archive.version >= 0 && archive.count != 0UZ, Rhino_error::invalid)
        .and_then([&archive] { return elements_of(archive.data, archive.count); })
        .and_then([&archive](auto bytes) {
            ON_Read3dmBufferArchive reader{bytes.size(), bytes.data(), false, archive.version, archive.opennurbs};
            std::unique_ptr<ON_Object> owned;
            const int outcome = reader.ReadObject(std::out_ptr(owned));
            return data::outcomes::require(outcome == 1, outcome == 3 ? Rhino_error::unsupported : Rhino_error::invalid)
                .and_then([&owned] { return data::outcomes::present(Object::Cast(owned.get()), Rhino_error::mismatched); })
                .transform([&owned](Object& typed) {
                    static_cast<void>(owned.release());
                    return std::unique_ptr<Object>{&typed};
                });
        });
}

template <std::invocable<ON_BinaryArchive&> Write, std::invocable<std::span<const std::uint8_t>> Use>
auto with_archive(Write write, Use use) {
    ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
    return std::invoke(write, archive)
        .and_then([&archive] { return elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
        .and_then([&use](std::span<const std::uint8_t> bytes) { return std::invoke(use, bytes); });
}

}
