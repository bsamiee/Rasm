#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(Same_layout<rhino_point, ON_3dPoint> && offsetof(rhino_point, y) == offsetof(ON_3dPoint, y) && offsetof(rhino_point, z) == offsetof(ON_3dPoint, z));
static_assert(Same_layout<rhino_vector, ON_3dVector> && offsetof(rhino_vector, y) == offsetof(ON_3dVector, y) && offsetof(rhino_vector, z) == offsetof(ON_3dVector, z));
static_assert(Same_layout<rhino_vector2d, ON_2dVector> && offsetof(rhino_vector2d, y) == offsetof(ON_2dVector, y));
static_assert(Same_layout<rhino_interval, ON_Interval> && offsetof(rhino_interval, t1) == offsetof(ON_Interval, m_t) + sizeof(double));
static_assert(Same_layout<rhino_bounding_box, ON_BoundingBox> && offsetof(rhino_bounding_box, max) == offsetof(ON_BoundingBox, m_max));
static_assert(Same_layout<rhino_line, ON_Line> && offsetof(rhino_line, to) == offsetof(ON_Line, to));
static_assert(Same_layout<rhino_plane, ON_Plane> && offsetof(rhino_plane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(rhino_plane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(rhino_plane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(rhino_plane, equation) == offsetof(ON_Plane, plane_equation));
static_assert(Same_layout<rhino_xform, ON_Xform> && offsetof(rhino_xform, xform) == offsetof(ON_Xform, m_xform));
static_assert(Same_layout<rhino_circle, ON_Circle> && offsetof(rhino_circle, radius) == offsetof(ON_Circle, radius));
static_assert(Same_layout<rhino_arc, ON_Arc> && offsetof(rhino_arc, angle) == sizeof(ON_Circle));
static_assert(
    Same_layout<rhino_ellipse, ON_Ellipse> && offsetof(rhino_ellipse, radius1) == offsetof(ON_Ellipse, radius) && offsetof(rhino_ellipse, radius2) == offsetof(ON_Ellipse, radius) + sizeof(double));
static_assert(Same_layout<rhino_sphere, ON_Sphere> && offsetof(rhino_sphere, radius) == offsetof(ON_Sphere, radius));
static_assert(Same_layout<rhino_cylinder, ON_Cylinder> && offsetof(rhino_cylinder, height1) == offsetof(ON_Cylinder, height)
              && offsetof(rhino_cylinder, height2) == offsetof(ON_Cylinder, height) + sizeof(double));
static_assert(std::same_as<decltype(rhino_mesh_parameters::subd_location), std::underlying_type_t<ON_SubDComponentLocation>>);

class Cancellation {
public:
    explicit Cancellation(rhino_cancellation asked) noexcept
        : asked_{asked} {
        std::ranges::for_each(terminator(), [this](ON_Terminator& asking) {
            asking.SetTerminationQueryCallbackFunction([](ON__UINT_PTR context) static noexcept { return std::bit_cast<const Cancellation*>(context)->poll(); }, std::bit_cast<ON__UINT_PTR>(this));
        });
    }

    Cancellation(Cancellation&&) = delete("ON_Terminator holds this address as its callback context");
    auto operator=(Cancellation&&) -> Cancellation& = delete("ON_Terminator holds this address as its callback context");

    auto terminator() [[clang::lifetimebound]] -> std::optional<ON_Terminator&> { return asked_.requested == nullptr ? std::nullopt : std::optional<ON_Terminator&>{terminator_}; }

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

struct Geometry_batch {
    const void* _Nonnull span;
    std::unique_ptr<ON_Geometry> (*_Nonnull extract)(const void* _Nonnull, std::size_t) noexcept;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

template <typename Element, std::ranges::sized_range Range, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity>
    requires std::convertible_to<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>, Element>
auto assign_range(ON_SimpleArray<Element>& array, const Range& range, Projection projection = {}) -> std::expected<void, Rhino_error> {
    return bounded_count<int>(std::ranges::size(range)).and_then([&](int count) {
        auto* const destination = array.Reserve(static_cast<std::size_t>(count));
        return require(array.Capacity() >= count, Rhino_error::out_of_memory).transform([&] {
            std::ranges::transform(range, destination, projection);
            array.SetCount(count);
        });
    });
}

template <std::ranges::sized_range Range,
    std::indirectly_regular_unary_invocable<std::ranges::iterator_t<const Range>> Projection = std::identity,
    typename Element = std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<const Range>>>>
auto simple_array_of(const Range& range, Projection projection = {}) -> std::expected<ON_SimpleArray<Element>, Rhino_error> {
    ON_SimpleArray<Element> array;
    return assign_range(array, range, projection).transform([&] { return std::move(array); });
}

// --- [CHECKS]

inline auto valid(double value) noexcept -> std::expected<double, Rhino_error> { return ON_IsValid(value) ? std::expected<double, Rhino_error>{value} : std::unexpected{Rhino_error::invalid}; }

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

inline auto plane_of(const rhino_plane& plane) -> std::expected<ON_Plane, Rhino_error> {
    ON_Plane decoded;
    decoded.origin = std::bit_cast<ON_3dPoint>(plane.origin);
    decoded.xaxis = std::bit_cast<ON_3dVector>(plane.xaxis);
    decoded.yaxis = std::bit_cast<ON_3dVector>(plane.yaxis);
    decoded.zaxis = std::bit_cast<ON_3dVector>(plane.zaxis);
    return decoded.UpdateEquation() && decoded.IsValid() ? std::expected<ON_Plane, Rhino_error>{decoded} : std::unexpected{Rhino_error::invalid};
}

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

inline auto line_of(const rhino_line& line) -> std::expected<ON_Line, Rhino_error> { return check(ON_Line{std::bit_cast<ON_3dPoint>(line.from), std::bit_cast<ON_3dPoint>(line.to)}); }

inline auto circle_of(const rhino_plane& plane, double radius) -> std::expected<ON_Circle, Rhino_error> {
    return plane_of(plane).and_then([radius](const ON_Plane& decoded) { return check(ON_Circle{decoded, radius}); });
}

inline auto circle_of(const rhino_circle& circle) -> std::expected<ON_Circle, Rhino_error> { return circle_of(circle.plane, circle.radius); }

inline auto arc_of(const rhino_arc& arc) -> std::expected<ON_Arc, Rhino_error> {
    return circle_of(arc.plane, arc.radius).and_then([angle = std::bit_cast<ON_Interval>(arc.angle)](const ON_Circle& circle) {
        return filled(ON_Arc{}, Rhino_error::invalid, [&](ON_Arc& decoded) { return decoded.Create(circle, angle); });
    });
}

inline auto ellipse_of(const rhino_ellipse& ellipse) -> std::expected<ON_Ellipse, Rhino_error> {
    return plane_of(ellipse.plane).and_then([&ellipse](const ON_Plane& plane) {
        return filled(ON_Ellipse{}, Rhino_error::invalid, [&](ON_Ellipse& decoded) { return decoded.Create(plane, ellipse.radius1, ellipse.radius2); });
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
        return require(heights.IsValid() && !heights.IsDecreasing(), Rhino_error::invalid).and_then([&] {
            ON_Cylinder decoded{circle};
            decoded.height[0] = cylinder.height1;
            decoded.height[1] = cylinder.height2;
            return check(decoded);
        });
    });
}

inline auto mesh_parameters_of(std::optional<const rhino_mesh_parameters&> parameters) -> std::expected<ON_MeshParameters, Rhino_error> {
    const auto build = [](const rhino_mesh_parameters& stated) static {
        return enumerator_of(static_cast<ON_SubDComponentLocation>(stated.subd_location)).transform([&stated](ON_SubDComponentLocation location) {
            ON_SubDDisplayParameters subd =
                stated.subd_absolute ? ON_SubDDisplayParameters::CreateFromAbsoluteDisplayDensity(stated.subd_density) : ON_SubDDisplayParameters::CreateFromDisplayDensity(stated.subd_density);
            subd.SetMeshLocation(location);
            ON_MeshParameters built;
            built.SetTolerance(stated.tolerance);
            built.SetRelativeTolerance(stated.relative_tolerance);
            built.SetMinimumTolerance(stated.minimum_tolerance);
            built.SetMinimumEdgeLength(stated.minimum_edge_length);
            built.SetMaximumEdgeLength(stated.maximum_edge_length);
            built.SetGridAspectRatio(stated.grid_aspect_ratio);
            built.SetGridAngleRadians(stated.grid_angle);
            built.SetGridAmplification(stated.grid_amplification);
            built.SetRefineAngleRadians(stated.refine_angle);
            built.SetGridMinCount(stated.grid_min_count);
            built.SetGridMaxCount(stated.grid_max_count);
            built.SetTextureRange(stated.texture_range);
            built.SetJaggedSeams(stated.jagged_seams);
            built.SetRefine(stated.refine);
            built.SetSimplePlanes(stated.simple_planes);
            built.SetComputeCurvature(stated.compute_curvature);
            built.SetClosedObjectPostProcess(stated.closed_object_post_process);
            built.SetDoublePrecision(stated.double_precision);
            built.SetSubDDisplayParameters(subd);
            return built;
        });
    };
    return parameters ? build(*parameters) : std::expected<ON_MeshParameters, Rhino_error>{ON_MeshParameters::DefaultMesh};
}

// --- [OBJECTS]

template <std::derived_from<ON_Object> Derived>
auto as(const ON_Object& object [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Rhino_error> {
    return present(Derived::Cast(&object), Rhino_error::mismatched);
}

template <std::derived_from<ON_Object> Derived>
auto as(const void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Rhino_error> {
    return present(static_cast<const ON_Object*>(lent), Rhino_error::invalid).and_then([](const ON_Object& object) { return as<Derived>(object); });
}

template <std::derived_from<ON_Geometry> Geometry>
auto adopt(std::unique_ptr<Geometry> geometry, Rhino_error refusal = Rhino_error::declined) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return geometry == nullptr ? std::unexpected{refusal} : std::expected<std::unique_ptr<ON_Geometry>, Rhino_error>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
    requires(!Outcome<std::invoke_result_t<Modify&, Geometry&>>)
auto modify(std::unique_ptr<Geometry> geometry, Modify modification, Rhino_error refusal = Rhino_error::declined) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return require(geometry && std::invoke(modification, *geometry), refusal).transform([&] { return std::unique_ptr<ON_Geometry>{std::move(geometry)}; });
}

template <std::derived_from<ON_Geometry> Geometry, std::invocable<Geometry&> Modify>
    requires std::same_as<std::invoke_result_t<Modify&, Geometry&>, std::expected<void, Rhino_error>>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Rhino_error> {
    return present(geometry.get(), Rhino_error::out_of_memory).and_then([&](Geometry& held) { return std::invoke(modification, held); }).transform([&geometry] {
        return std::unique_ptr<ON_Geometry>{std::move(geometry)};
    });
}

inline auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, Rhino_error> {
    return traverse(geometry, [](const ON_Geometry* element) static { return as<ON_Light>(element); });
}

extern "C" {

#pragma clang assume_nonnull begin

static inline void* _Nullable take_geometry_row(const void* _Nonnull const batch, std::size_t index) noexcept {
    const auto& rows = *static_cast<const Geometry_batch* _Nonnull>(batch);
    return rows.extract(rows.span, index).release();
}

#pragma clang assume_nonnull end
}

template <One_of<rhino_rows, rhino_owned_rows> Receiver, std::derived_from<ON_Geometry> Geometry, std::size_t Extent>
auto deliver_owned(const Receiver& receiver, std::ranges::contiguous_range auto&& rows, std::span<std::unique_ptr<Geometry>, Extent> copies) -> std::expected<void, Rhino_error> {
    const std::span metadata{rows};
    return require(metadata.size() == copies.size(), Rhino_error::mismatched).and_then([&] {
        return Overloaded{
            [&](const rhino_rows& plain) {
                deliver(plain, metadata);
                std::ranges::for_each(copies, [](std::unique_ptr<Geometry>& copy) static { static_cast<void>(copy.release()); });
                return std::expected<void, Rhino_error>{};
            },
            [&](const rhino_owned_rows& owned) {
                const auto extract = [](const void* _Nonnull const span, std::size_t index) static noexcept -> std::unique_ptr<ON_Geometry> {
                    const auto& slots = *static_cast<const std::span<std::unique_ptr<Geometry>, Extent>* _Nonnull>(span);
                    return index < slots.size() ? std::move(slots[index]) : nullptr;
                };
                const Geometry_batch batch{&copies, extract};
                return outcome_of(owned.receive(owned.context, static_cast<const void*>(metadata.data()), metadata.size(), &batch, take_geometry_row));
            }
        }(receiver);
    });
}

// --- [ARCHIVES]

template <std::derived_from<ON_Object> Object>
auto archived(const rhino_archive& archive) -> std::expected<std::unique_ptr<Object>, Rhino_error> {
    return require(archive.version >= 0 && archive.count != 0UZ, Rhino_error::invalid).and_then([&archive] { return elements_of(archive.data, archive.count); }).and_then([&archive](auto bytes) {
        ON_Read3dmBufferArchive reader{bytes.size(), bytes.data(), false, archive.version, archive.opennurbs};
        std::unique_ptr<ON_Object> owned;
        const int outcome = reader.ReadObject(std::out_ptr(owned));
        return require(outcome == 1, outcome == 3 ? Rhino_error::unsupported : Rhino_error::invalid)
            .and_then([&owned] { return present(Object::Cast(owned.get()), Rhino_error::mismatched); })
            .transform([&owned](Object& typed) {
                static_cast<void>(owned.release());
                return std::unique_ptr<Object>{&typed};
            });
    });
}

auto written(const ON_Object& object, const rhino_archive& like, std::invocable<const rhino_archive&> auto deliver) -> std::expected<void, Rhino_error> {
    return require(like.version >= 0, Rhino_error::invalid).and_then([&] {
        const auto version = like.version == 0 ? ON_BinaryArchive::CurrentArchiveVersion() : like.version;
        ON_Write3dmBufferArchive writer{0U, 0U, version, ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(version), ON::Version())};
        return require(writer.WriteObject(object), Rhino_error::failed).transform([&] {
            std::invoke(deliver,
                rhino_archive{
                    .data = static_cast<const std::uint8_t*>(writer.Buffer()), .count = writer.SizeOfArchive(), .version = writer.Archive3dmVersion(), .opennurbs = writer.ArchiveOpenNURBSVersion()
                });
        });
    });
}

}
