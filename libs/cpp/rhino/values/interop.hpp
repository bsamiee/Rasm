#pragma once

#include <ankerl/unordered_dense.h>
#include <dispatch/dispatch.h>
#include <pthread.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <memory_resource>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

extern "C" auto convert_wide_to_utf16(int test_byte_order,
    const wchar_t* _Nullable wide,
    int wide_count,
    std::uint16_t* _Nullable utf16,
    int utf16_count,
    unsigned int* _Nullable error_status,
    unsigned int error_mask,
    ON__UINT32 error_code_point,
    const wchar_t* _Nullable* _Nullable next) noexcept -> int asm("__Z25ON_ConvertWideCharToUTF16iPKwiPciPjjjPS0_");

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
static_assert(std::to_underlying(ON_SubDComponentLocation::Unset) == rasm_rhino_subd_location_unset && std::to_underlying(ON_SubDComponentLocation::ControlNet) == rasm_rhino_subd_location_control_net
              && std::to_underlying(ON_SubDComponentLocation::Surface) == rasm_rhino_subd_location_surface);

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [TEXT]

inline auto view_of(const ON_wString& text [[clang::lifetimebound]]) -> std::wstring_view { return std::wstring_view{text.Array(), text.UnsignedLength()}; }

// --- [SERVICES] ------------------------------------------------------------------------

class Text_rows {
public:
    auto units(std::wstring_view text) [[clang::lifetimebound]] -> std::span<const std::uint16_t> {
        const auto& [_, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
        const std::size_t capacity{text.size() * 2U};
        auto* const units = std::pmr::polymorphic_allocator<>{&units_}.allocate_object<std::uint16_t>(capacity);
        return std::views::counted(units, std::max(convert_wide_to_utf16(0, text.data(), static_cast<int>(text.size()), units, static_cast<int>(capacity), nullptr, mask, replacement, nullptr), 0));
    }

    auto units(const ON_wString& text) [[clang::lifetimebound]] -> std::span<const std::uint16_t> { return units(view_of(text)); }

    auto view(const auto& text) [[clang::lifetimebound]] -> rasm_rhino_text {
        return std::invoke([](std::span<const std::uint16_t> held) static { return rasm_rhino_text{.units = held.data(), .count = held.size()}; }, units(text));
    }

private:
    std::pmr::monotonic_buffer_resource units_{};
};

class Cancellation {
public:
    explicit Cancellation(rasm_rhino_cancellation asked) noexcept
        : asked_{asked} {
        std::ranges::for_each(terminator(), [this](ON_Terminator& asking) {
            asking.SetTerminationQueryCallbackFunction(
                [](ON__UINT_PTR context) static noexcept {
                    const auto& [state, requested] = std::bit_cast<const Cancellation*>(context)->asked_;
                    return requested(state);
                },
                std::bit_cast<ON__UINT_PTR>(this));
        });
    }

    ~Cancellation() = default;
    Cancellation(Cancellation&&) = delete("ON_Terminator holds this address as its callback context");
    auto operator=(Cancellation&&) -> Cancellation& = delete("ON_Terminator holds this address as its callback context");

    auto terminator() [[clang::lifetimebound]] -> std::optional<ON_Terminator&> { return asked_.requested == nullptr ? std::nullopt : std::optional<ON_Terminator&>{terminator_}; }

private:
    rasm_rhino_cancellation asked_;
    ON_Terminator terminator_{};
};

template <typename Value>
class Process_slots {
public:
    static auto slot_for(const ON_UUID& id) -> std::shared_ptr<Value> {
        [[clang::no_destroy]] static Registry registry;
        const std::scoped_lock lock{registry.guard};
        auto& held = registry.entries[id];
        return held == nullptr ? held = std::make_shared<Value>() : held;
    }

private:
    struct Registry {
        std::mutex guard{};
        ankerl::unordered_dense::map<ON_UUID, std::shared_ptr<Value>, ON_UuidHasher> entries{};
    };
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [THREADS]

inline auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

inline auto require_main_thread() noexcept -> std::expected<void, Rhino_error> { return require(on_main_thread(), Rhino_error::declined); }

template <typename Owned>
struct Release_on_main_thread {
    static auto operator()(Owned* _Nullable owned) noexcept -> void {
        constexpr auto destroy = [](void* _Nullable address) static noexcept { contain([address] { const std::unique_ptr<Owned> adopted{static_cast<Owned*>(address)}; }); };
        owned == nullptr || on_main_thread() ? destroy(owned) : dispatch_async_f(dispatch_get_main_queue(), owned, destroy);
    }
};

// --- [LOOKUPS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Rhino_error> { return present(CRhinoDoc::FromRuntimeSerialNumber(serial), Rhino_error::missing); }

inline auto view_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoView>, Rhino_error> { return present(CRhinoView::FromRuntimeSerialNumber(serial), Rhino_error::missing); }

inline auto display_attributes_of(const rasm_rhino_uuid& mode) -> std::expected<std::reference_wrapper<const CDisplayPipelineAttributes>, Rhino_error> {
    return present(CRhinoDisplayAttrsMgr::FindDisplayAttrs(std::bit_cast<ON_UUID>(mode)), Rhino_error::missing);
}

inline auto viewport_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoViewport>, Rhino_error> {
    return present(CRhinoViewport::FromRuntimeSerialNumber(serial), Rhino_error::missing);
}

inline auto object_of(const rasm_rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Rhino_error> {
    return present(object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id)), Rhino_error::missing);
}

inline auto identity_of(const CRhinoObject& object) -> rasm_rhino_object { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rasm_rhino_uuid>(object.ModelObjectId())}; }

inline auto objects_in(CRhinoObjectIterator& source [[clang::lifetimebound]]) -> std::ranges::subrange<Object_cursor, std::default_sentinel_t> {
    return {Object_cursor{source}, std::default_sentinel};
}

template <auto Count, typename Table, typename Row = std::remove_cvref_t<decltype(std::declval<const Table&>()[0])>>
    requires std::is_invocable_r_v<int, decltype(Count), const Table&> && requires(const Row& row) {
        { row.IsDeleted() } -> std::convertible_to<bool>;
    }
auto live_rows(const Table& table [[clang::lifetimebound]]) {
    return std::views::indices(std::invoke(Count, table))
           | std::views::transform([&table](int index) -> const Row& { return table[index]; })
           | std::views::filter([](const Row& row) static { return !row.IsDeleted(); });
}

inline constexpr auto uuid_less = [](const ON_UUID& left, const ON_UUID& right) static noexcept { return ON_UuidCompare(left, right) < 0; };

// --- [COMPONENTS]

inline auto reference_of(const rasm_rhino_object_component& stated) -> std::expected<std::optional<CRhinoObjRef>, Rhino_error> {
    return decode_optional(
        ON_UuidIsNil(std::bit_cast<ON_UUID>(stated.object.id)) ? std::nullopt : std::optional<const rasm_rhino_object_component&>{stated}, [](const rasm_rhino_object_component& held) static {
            return object_of(held.object).transform([&held](const CRhinoObject& object) {
                CRhinoObjRef reference{&object};
                reference.SetSelectionComponent(ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(held.component.type), held.component.index});
                return reference;
            });
        });
}

inline auto component_of(const CRhinoObjRef& reference) -> rasm_rhino_object_component {
    return {
        .object = {.document = reference.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rasm_rhino_uuid>(reference.ObjectUuid())},
        .component = std::bit_cast<rasm_rhino_component_index>(reference.GeometryComponentIndex())
    };
}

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

inline auto plane_record(const ON_Plane& plane) -> rasm_rhino_plane {
    const auto& equation = plane.plane_equation;
    return rasm_rhino_plane{
        .origin = std::bit_cast<rasm_rhino_point>(plane.origin),
        .xaxis = std::bit_cast<rasm_rhino_vector>(plane.xaxis),
        .yaxis = std::bit_cast<rasm_rhino_vector>(plane.yaxis),
        .zaxis = std::bit_cast<rasm_rhino_vector>(plane.zaxis),
        .equation = {equation.x, equation.y, equation.z, equation.d}
    };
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

// --- [MESHING]

inline auto mesh_parameters_of(const rasm_rhino_mesh_parameters& stated) -> std::expected<ON_MeshParameters, Rhino_error> {
    return enumerator_of(stated.subd_location).transform([&stated](rasm_rhino_subd_location location) {
        ON_SubDDisplayParameters subd =
            stated.subd_absolute ? ON_SubDDisplayParameters::CreateFromAbsoluteDisplayDensity(stated.subd_density) : ON_SubDDisplayParameters::CreateFromDisplayDensity(stated.subd_density);
        subd.SetMeshLocation(static_cast<ON_SubDComponentLocation>(std::to_underlying(location)));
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
}

inline auto mesh_parameters_of(const rasm_rhino_mesh_parameters* _Nullable stated) -> std::expected<ON_MeshParameters, Rhino_error> {
    return stated == nullptr ? std::expected<ON_MeshParameters, Rhino_error>{ON_MeshParameters::DefaultMesh} : mesh_parameters_of(*stated);
}

// --- [TEXT]

inline auto wide_text(const rasm_rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return require(std::in_range<int>(text.count), Rhino_error::invalid).and_then([&text] { return elements_of(text.units, text.count); }).transform([](std::span<const std::uint16_t> units) static {
        const auto& [_, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
        const auto count = static_cast<int>(units.size());
        ON_wString wide;
        std::ranges::for_each(borrowed(wide.ReserveArray(units.size())),
            [&](wchar_t& first) { wide.SetLength(static_cast<std::size_t>(std::max(ON_ConvertUTF16ToWideChar(0, units.data(), count, &first, count, nullptr, mask, replacement, nullptr), 0))); });
        return wide;
    });
}

// --- [ARCHIVES]

template <std::derived_from<ON_Object> Object>
auto archived(const rasm_rhino_archive& archive) -> std::expected<std::unique_ptr<Object>, Rhino_error> {
    return elements_of(archive.data, archive.count).and_then([&archive](std::span<const std::uint8_t> bytes) {
        ON_Read3dmBufferArchive reader{bytes.size(), bytes.data(), false, archive.version, archive.opennurbs};
        ON_Object* read{};
        const int outcome = reader.ReadObject(&read);
        std::unique_ptr<ON_Object> owned{read};
        return require(outcome == 1, Rhino_error::invalid).and_then([&owned] { return present(Object::Cast(owned.get()), Rhino_error::mismatched); }).transform([&owned](Object&) {
            return std::unique_ptr<Object>{static_cast<Object*>(owned.release())};
        });
    });
}

auto written(const ON_Object& object, const rasm_rhino_archive& like, std::invocable<const rasm_rhino_archive&> auto deliver) -> std::expected<void, Rhino_error> {
    ON_Write3dmBufferArchive writer{0U, 0U, like.version, ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(like.version), ON::Version())};
    return require(writer.WriteObject(object), Rhino_error::failed).transform([&] {
        std::invoke(deliver,
            rasm_rhino_archive{
                .data = static_cast<const std::uint8_t*>(writer.Buffer()), .count = writer.SizeOfArchive(), .version = writer.Archive3dmVersion(), .opennurbs = writer.ArchiveOpenNURBSVersion()
            });
    });
}

// --- [COLORS]

inline auto color_of(rasm_rhino_color color) -> ON_Color { return ON_Color{std::rotr(std::byteswap(color.argb ^ 0xFF000000U), 8)}; }

inline auto argb_of(const ON_Color& color) -> std::uint32_t { return std::byteswap(std::rotl(static_cast<unsigned int>(color), 8)) ^ 0xFF000000U; }

// --- [PIXELS]

inline auto pixels_of(CRhinoDib& dib [[clang::lifetimebound]]) -> std::expected<rasm_rhino_pixels, Rhino_error> {
    return require(dib.IncreaseColorDepth(32) && dib.IsAllocated(), Rhino_error::declined).transform([&dib] {
        const std::size_t stride{dib.ScanWidth()};
        return rasm_rhino_pixels{
            .data = dib.FindDIBBits(),
            .length = stride * static_cast<std::size_t>(dib.Height()),
            .stride = stride,
            .region = {.x = 0, .y = 0, .width = static_cast<std::int32_t>(dib.Width()), .height = static_cast<std::int32_t>(dib.Height())},
            .format = std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8),
            .pixel_size = sizeof(std::uint32_t),
            .bottom_up = true,
            .reserved = {}
        };
    });
}

inline auto rows_of(const rasm_rhino_pixels& pixels) {
    return require(pixels.data != nullptr && pixels.pixel_size != 0U && pixels.region.width >= 0 && pixels.region.height >= 0
                       && pixels.stride / pixels.pixel_size >= static_cast<std::size_t>(pixels.region.width),
        Rhino_error::invalid)
        .and_then([&pixels] { return require(pixels.region.height == 0 || pixels.stride <= pixels.length / static_cast<std::size_t>(pixels.region.height), Rhino_error::out_of_range); })
        .and_then([&pixels] { return elements_of(static_cast<std::byte*>(pixels.data), pixels.length); })
        .transform([pixels](std::span<std::byte> bytes) {
            return std::views::indices(static_cast<std::size_t>(pixels.region.height)) | std::views::transform([bytes, pixels](std::size_t index) {
                return bytes.subspan(
                    (pixels.bottom_up ? static_cast<std::size_t>(pixels.region.height) - 1U - index : index) * pixels.stride, static_cast<std::size_t>(pixels.region.width) * pixels.pixel_size);
            });
        });
}

}
