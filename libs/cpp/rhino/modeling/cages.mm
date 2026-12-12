#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/modeling/cages.h"

#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Control_kind : std::uint8_t {
    curves = 1,
    surfaces = 2,
    cage = 3,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto corners = std::to_array<std::array<int, 3>>({{0, 0, 0}, {1, 0, 0}, {1, 1, 0}, {0, 1, 0}, {0, 0, 1}, {1, 0, 1}, {1, 1, 1}, {0, 1, 1}});
constexpr auto axes = std::array{0, 1, 2};
constexpr auto coordinates_per_point = static_cast<int>(sizeof(ON_4dPoint) / sizeof(double));

// --- [GEOMETRY] ------------------------------------------------------------------------

auto counts_of(const ON_NurbsCage& cage) -> std::array<int, 3> { return {cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)}; }

auto grid_index(int index, std::array<int, 3> counts) -> std::array<int, 3> { return {index / counts[2] / counts[1], (index / counts[2]) % counts[1], index % counts[2]}; }

auto capacity_of(std::array<int, 3> counts) -> std::expected<int, Refusal> {
    int capacity{coordinates_per_point};
    return ckd_mul(&capacity, capacity, counts[0]) || ckd_mul(&capacity, capacity, counts[1]) || ckd_mul(&capacity, capacity, counts[2]) ? std::unexpected{Refusal::out_of_range}
                                                                                                                                         : std::expected<int, Refusal>{capacity};
}

auto knot_count_of(const ON_NurbsCage& cage) -> int { return cage.KnotCount(0) + cage.KnotCount(1) + cage.KnotCount(2); }

auto axis_knots(const ON_NurbsCage& cage [[clang::lifetimebound]], int axis) {
    return std::views::indices(cage.KnotCount(axis)) | std::views::transform([&cage, axis](int index) { return cage.Knot(axis, index); });
}

auto grid_point(const ON_NurbsCage& cage, std::array<int, 3> at) -> ON_4dPoint {
    ON_4dPoint point{ON_4dPoint::Nan};
    const bool read = cage.GetCV(at[0], at[1], at[2], point);
    return read ? point : ON_4dPoint::Nan;
}

auto rest_transform(const ON_NurbsCage& cage, const rasm_rhino_cage& definition) -> std::expected<ON_Xform, Refusal> {
    const auto box = std::bit_cast<std::array<ON_3dPoint, corners.size()>>(definition.box_corners);
    const auto origin = box[0];
    const auto axis_u = box[1] - origin;
    const auto axis_v = box[3] - origin;
    const auto axis_w = box[4] - origin;
    const ON_Xform frame{origin, axis_u, axis_v, axis_w};
    const auto dimensions = std::array{axis_u, axis_v, axis_w};
    const double tolerance = ON_ZERO_TOLERANCE + ON_SQRT_EPSILON * std::max({axis_u.Length(), axis_v.Length(), axis_w.Length()});
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    return require(frame.Rank() == 1 + std::ranges::count_if(dimensions, [](const ON_3dVector& axis) static { return !axis.IsZero(); })
                       && std::ranges::all_of(std::views::indices(corners.size()),
                           [&](std::size_t index) {
                               const auto [at_u, at_v, at_w] = corners[index];
                               const auto rest = frame * ON_3dPoint{static_cast<double>(at_u), static_cast<double>(at_v), static_cast<double>(at_w)};
                               return box[index].IsValid() && box[index].DistanceTo(rest) <= tolerance;
                           }),
        Refusal::invalid)
        .and_then([&] {
            const auto span = [&](int axis, const ON_3dVector& direction) { return direction.IsZero() ? 0.0 : domains[static_cast<std::size_t>(axis)].Length(); };
            const auto scale = ON_Xform::DiagonalTransformation(span(0, axis_u), span(1, axis_v), span(2, axis_w));
            const auto shift = ON_Xform::TranslationTransformation(domains[0].Min(), domains[1].Min(), domains[2].Min());
            const auto basis = ON_Xform{ON_3dPoint::Origin, axis_u, axis_v, axis_w};
            return check(shift * scale * basis.Inverse() * ON_Xform::TranslationTransformation(ON_3dPoint::Origin - origin));
        });
}

auto description_of(const ON_NurbsCage& cage, std::optional<const ON_Xform&> world_to_parameter) -> rasm_rhino_cage {
    const auto counts = counts_of(cage);
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    auto parameter_to_world = world_to_parameter ? *world_to_parameter : ON_Xform::ZeroTransformation;
    const bool has_rest_frame = world_to_parameter && parameter_to_world.Invert();
    rasm_rhino_cage result{.box_corners = {}, .order = {cage.Order(0), cage.Order(1), cage.Order(2)}, .cv_count = {counts[0], counts[1], counts[2]}, .rational = cage.IsRational(), .reserved = {}};
    std::ranges::transform(corners, std::span{result.box_corners}.begin(), [&](std::array<int, 3> end) {
        const auto [at_u, at_v, at_w] = end;
        const auto point = has_rest_frame ? parameter_to_world * ON_3dPoint{domains[0][at_u], domains[1][at_v], domains[2][at_w]}
                                          : ON_3dPoint{grid_point(cage, {at_u * (counts[0] - 1), at_v * (counts[1] - 1), at_w * (counts[2] - 1)})};
        return std::bit_cast<rasm_rhino_point>(point);
    });
    return result;
}

auto set_points(ON_NurbsCage& cage, std::invocable<int, std::array<int, 3>> auto point_at) -> bool {
    const auto counts = counts_of(cage);
    return std::ranges::all_of(std::views::indices(cage.CVCount()), [&](int index) {
        const auto address = grid_index(index, counts);
        const auto [at_u, at_v, at_w] = address;
        const auto point = std::invoke(point_at, index, address);
        return point.IsValid() && point.w != 0.0 && cage.SetCV(at_u, at_v, at_w, point);
    });
}

auto set_knots(ON_NurbsCage& cage, std::invocable<int, int> auto knot_at) -> bool {
    return std::ranges::all_of(axes, [&](int axis) {
        return std::ranges::all_of(std::views::indices(cage.KnotCount(axis)), [&](int index) {
            const auto knot = std::invoke(knot_at, axis, index);
            return ON_IsValid(knot) && cage.SetKnot(axis, index, knot);
        });
    });
}

auto write_lattice(ON_NurbsCage& cage, std::span<const double> points, std::span<const double> knots, bool rational) -> std::expected<void, Refusal> {
    const auto counts = counts_of(cage);
    const auto knot_counts = axes | std::views::transform([&cage](int axis) { return cage.KnotCount(axis); });
    const std::array offsets{0UZ, static_cast<std::size_t>(knot_counts[0]), static_cast<std::size_t>(knot_counts[0]) + static_cast<std::size_t>(knot_counts[1])};
    return capacity_of(counts)
        .and_then([&](int capacity) {
            return require(
                (points.empty() || std::cmp_equal(points.size(), capacity)) && (knots.empty() || (!points.empty() && std::cmp_equal(knots.size(), knot_count_of(cage)))), Refusal::mismatched);
        })
        .and_then([&] {
            const bool weighted = rational || std::ranges::any_of(std::views::indices(points.size() / coordinates_per_point), [&](std::size_t index) {
                const double weight = points[(index + 1U) * coordinates_per_point - 1U];
                return std::bit_cast<std::uint64_t>(weight) != std::bit_cast<std::uint64_t>(1.0);
            });
            const auto cv_at = [&](int index, std::array<int, 3>) {
                const auto cv = points.subspan(static_cast<std::size_t>(index) * coordinates_per_point, coordinates_per_point);
                return ON_4dPoint{cv[0], cv[1], cv[2], cv[3]};
            };
            const auto knot_at = [&](int axis, int index) { return knots[offsets[static_cast<std::size_t>(axis)] + static_cast<std::size_t>(index)]; };
            return require((!weighted || cage.MakeRational()) && (points.empty() || set_points(cage, cv_at)) && (knots.empty() || set_knots(cage, knot_at)) && cage.IsValid(), Refusal::invalid);
        });
}

auto build_cage(ON_NurbsCage& cage, const rasm_rhino_cage_definition& definition) -> std::expected<void, Refusal> {
    const auto& dimensions = definition.dimensions;
    const auto [order0, order1, order2] = std::to_array(dimensions.order);
    const auto [count0, count1, count2] = std::to_array(dimensions.cv_count);
    const auto box = std::bit_cast<std::array<ON_3dPoint, corners.size()>>(dimensions.box_corners);
    return capacity_of({count0, count1, count2})
        .and_then([&](int) {
            return require(order0 >= 2 && order1 >= 2 && order2 >= 2 && order0 <= count0 && order1 <= count1 && order2 <= count2 && std::ranges::all_of(box, &ON_3dPoint::IsValid), Refusal::invalid);
        })
        .and_then([&] { return require(cage.Create(box.data(), order0, order1, order2, count0, count1, count2), Refusal::out_of_memory); })
        .and_then([&] {
            return build_from([&](std::span<const double> points, std::span<const double> knots) { return write_lattice(cage, points, knots, dimensions.rational); },
                elements_of(definition.homogeneous_points, definition.coordinate_count),
                elements_of(definition.knots, definition.knot_count));
        });
}

auto read_cage(const ON_NurbsCage& cage, rasm_rhino_cage definition, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots) -> std::expected<rasm_rhino_cage, Refusal> {
    const auto counts = counts_of(cage);
    return capacity_of(counts).and_then([&](int capacity) {
        ON_SimpleArray<double> values;
        ON_SimpleArray<double> parameters;
        const auto reserved = values.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(static_cast<std::size_t>(knot_count_of(cage)));
        return require(reserved, Refusal::out_of_memory).transform([&] {
            std::ranges::for_each(std::views::indices(cage.CVCount()), [&](int index) {
                const auto point = std::bit_cast<std::array<double, coordinates_per_point>>(grid_point(cage, grid_index(index, counts)));
                values.Append(coordinates_per_point, point.data());
            });
            auto knots_in_order = axes | std::views::transform([&](int axis) { return axis_knots(cage, axis); }) | std::views::join;
            std::ranges::for_each(knots_in_order, [&](double knot) { parameters.Append(knot); });
            coordinates = std::move(values);
            knots = std::move(parameters);
            return definition;
        });
    });
}

auto insert_lattice_knot(const ON_NurbsCage& source, int axis, double knot, int multiplicity, int needed, ON_NurbsCage& refined) -> std::expected<void, Refusal> {
    const auto counts = counts_of(source);
    const auto refined_axis = static_cast<std::size_t>(axis);
    const auto inner_axis = (refined_axis + 1U) % axes.size();
    const auto innermost_axis = (refined_axis + 2U) % axes.size();
    const int count = counts[refined_axis];
    const int width = counts[inner_axis] * counts[innermost_axis] * coordinates_per_point;
    const auto point_offset = [&](const std::array<int, 3>& at) {
        return static_cast<std::size_t>(at[refined_axis]) * static_cast<std::size_t>(width)
               + (static_cast<std::size_t>(at[inner_axis]) * static_cast<std::size_t>(counts[innermost_axis]) + static_cast<std::size_t>(at[innermost_axis])) * coordinates_per_point;
    };
    auto buffered = counts;
    return require(!ckd_add(&buffered[refined_axis], count, multiplicity), Refusal::out_of_range).and_then([&] { return capacity_of(buffered); }).and_then([&](int capacity) {
        auto enlarged = counts;
        enlarged[refined_axis] += needed;
        std::vector<double> values(static_cast<std::size_t>(capacity));
        std::vector<double> knots(static_cast<std::size_t>(source.KnotCount(axis)) + static_cast<std::size_t>(multiplicity));
        std::ranges::copy(axis_knots(source, axis), knots.begin());
        std::ranges::for_each(std::views::indices(source.CVCount()), [&](int index) {
            const auto at = grid_index(index, counts);
            const auto point = std::bit_cast<std::array<double, coordinates_per_point>>(grid_point(source, at));
            std::ranges::copy(point, std::span{values}.subspan(point_offset(at), point.size()).begin());
        });
        const auto point_at = [&](int, std::array<int, 3> at) {
            const auto cv = std::span{values}.subspan(point_offset(at), coordinates_per_point);
            return ON_4dPoint{cv[0], cv[1], cv[2], cv[3]};
        };
        const auto knot_at = [&](int direction, int index) { return direction == axis ? knots[static_cast<std::size_t>(index)] : source.Knot(direction, index); };
        return require(ON_InsertKnot(knot, multiplicity, width, source.Order(axis), count, width, values.data(), knots.data(), nullptr) == needed, Refusal::declined)
            .and_then([&] { return require(refined.Create(3, source.IsRational(), source.Order(0), source.Order(1), source.Order(2), enlarged[0], enlarged[1], enlarged[2]), Refusal::out_of_memory); })
            .and_then([&] { return require(set_points(refined, point_at) && set_knots(refined, knot_at) && refined.IsValid(), Refusal::invalid); });
    });
}

auto refine(const ON_NurbsCage& source, int axis, double knot, int multiplicity, ON_NurbsCage& refined) -> std::expected<void, Refusal> {
    return require(source.Domain(axis).Includes(knot, true) && multiplicity > 0 && multiplicity < source.Order(axis), Refusal::out_of_range).and_then([&] {
        const auto needed = multiplicity - static_cast<int>(std::ranges::count(axis_knots(source, axis), knot));
        return needed > 0 ? insert_lattice_knot(source, axis, knot, multiplicity, needed, refined) : std::expected<void, Refusal>{}.transform([&] { refined = source; });
    });
}

// --- [CONTROLS] ------------------------------------------------------------------------

auto add_localizer(ON_MorphControl& control, const rasm_rhino_localizer& localizer) -> std::expected<void, Refusal> {
    const auto support = localizer.support_distance;
    const auto falloff = localizer.falloff_distance;
    const auto added = [&] -> std::expected<bool, Refusal> {
        switch (localizer.kind) {
        case rasm_rhino_localizer_kind_control:
            return control.AddControlLocalizer(support, falloff);
        case rasm_rhino_localizer_kind_sphere:
            return point_of(localizer.shape.center).transform([&](ON_3dPoint point) { return control.AddSphereLocalizer(point, support, falloff); });
        case rasm_rhino_localizer_kind_cylinder:
            return line_of(localizer.shape.axis).transform([&](ON_Line axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
        case rasm_rhino_localizer_kind_box:
            return check(std::bit_cast<ON_BoundingBox>(localizer.shape.box)).transform([&](ON_BoundingBox box) { return control.AddBoxLocalizer(box, support, falloff); });
        case rasm_rhino_localizer_kind_plane:
            return plane_of(localizer.shape.plane).transform([&](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
        case rasm_rhino_localizer_kind_convex:
            return elements_of(localizer.shape.convex.planes, localizer.shape.convex.count)
                .and_then([](std::span<const rasm_rhino_plane> planes) { return decode_each(planes, plane_of); })
                .and_then([](const std::vector<ON_Plane>& planes) { return simple_array_of(planes); })
                .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
        }
        return std::unexpected{Refusal::invalid};
    };
    return require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), Refusal::invalid).and_then(added).and_then([](bool accepted) {
        return require(accepted, Refusal::invalid);
    });
}

auto inherited_localizers(ON_MorphControl& control, std::span<const std::uint8_t> bytes) -> std::expected<void, Refusal> {
    const auto read = [&] {
        ON_Read3dmBufferArchive archive{bytes.size(), bytes.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        int count{};
        return require(
            archive.ReadInt(&count) && count >= 0 && std::cmp_less_equal(count, bytes.size()) && (count == 0 || control.m_localizers.Reserve(static_cast<std::size_t>(count))), Refusal::invalid)
            .and_then(
                [&] { return require(std::ranges::all_of(std::views::indices(count), [&](int) { return control.m_localizers.AppendNew().Read(archive); }) && archive.AtEnd(), Refusal::invalid); });
    };
    return bytes.empty() ? std::expected<void, Refusal>{} : read();
}

auto localizer_archive(std::optional<const ON_MorphControl&> control) -> std::expected<ON_SimpleArray<std::uint8_t>, Refusal> {
    const auto write = [](const ON_MorphControl& shape) {
        ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        const auto& rows = shape.m_localizers;
        return require(archive.WriteInt(rows.Count()) && std::ranges::all_of(rows, [&](const ON_Localizer& row) { return row.Write(archive); }), Refusal::failed)
            .and_then([&] { return elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
            .and_then([](std::span<const std::uint8_t> bytes) { return simple_array_of(bytes); });
    };
    return control && control->m_localizers.Count() != 0 ? write(*control) : std::expected<ON_SimpleArray<std::uint8_t>, Refusal>{};
}

auto read_volume(const ON_Geometry& geometry, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots, std::optional<ON_SimpleArray<std::uint8_t>&> localizers)
    -> std::expected<rasm_rhino_cage, Refusal> {
    const auto control = borrowed(ON_MorphControl::Cast(&geometry));
    const auto volume = control ? require(std::cmp_equal(control->m_varient, std::to_underlying(Control_kind::cage)), Refusal::mismatched).transform([&] { return std::cref(control->m_nurbs_cage); })
                                : cast<ON_NurbsCage>(geometry);
    const auto check_cage = [](const ON_NurbsCage& cage) { return require(cage.Dimension() == 3 && cage.IsValid(), Refusal::invalid).transform([&] { return std::cref(cage); }); };
    const auto publish = [&](ON_SimpleArray<std::uint8_t>&& bytes, rasm_rhino_cage description) {
        return localizers
            .transform([&](ON_SimpleArray<std::uint8_t>& destination) {
                destination = std::move(bytes);
                return description;
            })
            .value_or(description);
    };
    return volume.and_then(check_cage).and_then([&](const ON_NurbsCage& cage) {
        const auto transform = control.and_then([](const ON_MorphControl& held) { return std::optional<const ON_Xform&>{held.m_nurbs_cage0}; });
        auto archive = localizers ? localizer_archive(control) : std::expected<ON_SimpleArray<std::uint8_t>, Refusal>{};
        return std::move(archive).and_then([&](ON_SimpleArray<std::uint8_t> bytes) {
            return read_cage(cage, description_of(cage, transform), points, knots).transform([&](rasm_rhino_cage description) { return publish(std::move(bytes), description); });
        });
    });
}

auto shape_volume(ON_MorphControl& control, const rasm_rhino_cage_definition& definition) -> std::expected<void, Refusal> {
    control.m_varient = std::to_underlying(Control_kind::cage);
    return build_cage(control.m_nurbs_cage, definition)
        .and_then([&] { return rest_transform(control.m_nurbs_cage, definition.dimensions); })
        .transform([&control](ON_Xform transform) { control.m_nurbs_cage0 = transform; })
        .and_then([&] { return elements_of(definition.localizers, definition.localizer_size); })
        .and_then([&](std::span<const std::uint8_t> bytes) { return inherited_localizers(control, bytes); });
}

auto shape_control(ON_MorphControl& control, const rasm_rhino_control_definition& definition) -> std::expected<void, Refusal> {
    switch (definition.kind) {
    case rasm_rhino_control_kind_cage:
        return shape_volume(control, definition.geometry.cage);
    case rasm_rhino_control_kind_curves:
        return build_from(
            [&](const ON_NurbsCurve& origin, const ON_NurbsCurve& target) {
                control.m_varient = std::to_underlying(Control_kind::curves);
                control.m_nurbs_curve0 = origin;
                control.m_nurbs_curve = target;
                control.m_nurbs_curve_domain = origin.Domain();
                return require(control.IsValid(), Refusal::invalid);
            },
            geometry_of<ON_NurbsCurve>(definition.geometry.pair.origin),
            geometry_of<ON_NurbsCurve>(definition.geometry.pair.target));
    case rasm_rhino_control_kind_surfaces:
        return build_from(
            [&](const ON_Surface& origin, const ON_Surface& target) {
                control.m_varient = std::to_underlying(Control_kind::surfaces);
                const bool converted = origin.GetNurbForm(control.m_nurbs_surface0) != 0 && target.GetNurbForm(control.m_nurbs_surface) != 0;
                const auto domain = std::span{control.m_nurbs_surface_domain};
                std::ranges::transform(std::views::indices(domain.size()), domain.begin(), [&](std::size_t axis) { return control.m_nurbs_surface0.Domain(static_cast<int>(axis)); });
                return require(converted && control.IsValid(), Refusal::invalid);
            },
            geometry_of<ON_Surface>(definition.geometry.pair.origin),
            geometry_of<ON_Surface>(definition.geometry.pair.target));
    }
    return std::unexpected{Refusal::invalid};
}

auto install_control(const CRhinoMorphControl& original, const ON_MorphControl& shape, bool grips) -> std::expected<rasm_rhino_uuid, Refusal> {
    auto placed = std::make_unique<CRhinoMorphControl>(original.Attributes());
    return require(placed->SetControl(shape), Refusal::invalid).and_then([&] {
        auto selection = grips ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
        std::ranges::for_each(selection, [&](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
        return require(original.Document()->ReplaceObject(CRhinoObjRef{&original}, placed.get()), Refusal::declined).transform([&] {
            auto* const installed = placed.release();
            std::ranges::for_each(selection, [&](CRhinoCopyGripsHelper& saved) { saved.RestoreGripStatus(installed); });
            return std::bit_cast<rasm_rhino_uuid>(installed->ModelObjectId());
        });
    });
}

auto replace_volume(const CRhinoMorphControl& original, const rasm_rhino_cage_definition& definition) -> std::expected<rasm_rhino_uuid, Refusal> {
    const auto id = identity_of(original);
    const bool grips = original.GripsOn() != 0;
    return require(!grips || id.document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), Refusal::unsupported)
        .and_then([&] { return present(original.Control(), Refusal::invalid); })
        .and_then([&](const ON_MorphControl& previous) {
            ON_MorphControl shape;
            return require(std::cmp_equal(previous.m_varient, std::to_underlying(Control_kind::cage)), Refusal::mismatched).and_then([&] { return shape_volume(shape, definition); }).and_then([&] {
                shape.m_captive_id = previous.m_captive_id;
                shape.m_sporh_bQuickPreview = previous.m_sporh_bQuickPreview;
                shape.m_sporh_bPreserveStructure = previous.m_sporh_bPreserveStructure;
                shape.m_sporh_tolerance = previous.m_sporh_tolerance;
                return install_control(original, shape, grips);
            });
        });
}

template <std::predicate<CRhinoCageObject&> Place>
auto place_cage(const ON_3dmObjectAttributes& attributes, const ON_NurbsCage& cage, Place place) -> std::expected<rasm_rhino_uuid, Refusal> {
    auto placed = std::make_unique<CRhinoCageObject>(attributes);
    return require(placed->SetCage(cage), Refusal::invalid).and_then([&] { return require(std::invoke(place, *placed), Refusal::declined); }).transform([&] {
        return std::bit_cast<rasm_rhino_uuid>(placed.release()->ModelObjectId());
    });
}

auto set_cage(rasm_rhino_object object, const rasm_rhino_cage_definition& definition) -> std::expected<rasm_rhino_uuid, Refusal> {
    const auto place = [&](const ON_3dmObjectAttributes& attributes, auto write) {
        ON_NurbsCage cage;
        return build_cage(cage, definition).and_then([&] { return place_cage(attributes, cage, write); });
    };
    const auto replace = [&](const CRhinoObject& found) {
        const auto* const control = CRhinoMorphControl::Cast(&found);
        return control != nullptr ? replace_volume(*control, definition) : cast<CRhinoCageObject>(found).and_then([&](const CRhinoCageObject& original) {
            return place(original.Attributes(), [&](CRhinoCageObject& cage) { return original.Document()->ReplaceObject(CRhinoObjRef{&original}, &cage); });
        });
    };
    return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id))
               ? document_of(object.document).and_then([&](CRhinoDoc& doc) { return place(doc.DefaultObjectAttributes(), [&](CRhinoCageObject& cage) { return doc.AddObject(&cage); }); })
               : object_of(object).and_then(replace);
}

auto create_control(const rasm_rhino_control_definition& definition, std::span<const rasm_rhino_localizer> localizers) -> std::expected<std::unique_ptr<ON_MorphControl>, Refusal> {
    auto made = std::make_unique<ON_MorphControl>();
    const auto localize = [&](std::expected<void, Refusal> ready, const rasm_rhino_localizer& row) { return ready.and_then([&] { return add_localizer(*made, row); }); };
    return std::ranges::fold_left(localizers, shape_control(*made, definition), localize).transform([&] { return std::move(made); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_cages_cage_set(rasm_rhino_object object, const rasm_rhino_cage_definition* definition, rasm_rhino_uuid* id) noexcept {
    return boundary(borrowed(id), [object](const rasm_rhino_cage_definition& data) { return set_cage(object, data); }, borrowed(definition));
}

extern "C" rasm_rhino_status rasm_rhino_cages_cage_read(const void* geometry, rasm_rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers) noexcept {
    return boundary(
        borrowed(cage),
        [=](ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            const auto archive = borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(localizers));
            return geometry_of<ON_Geometry>(geometry).and_then([&](const ON_Geometry& lent) { return read_volume(lent, points, parameters, archive); });
        },
        borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rasm_rhino_status rasm_rhino_cages_cage_refine(
    const rasm_rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rasm_rhino_cage* cage, void* homogeneous_points, void* knots) noexcept {
    return boundary(
        borrowed(cage),
        [knot, &direction, &multiplicity](const rasm_rhino_cage_definition& data, ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            ON_NurbsCage original;
            ON_NurbsCage refined;
            return require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(knot), Refusal::out_of_range)
                .and_then([&] { return build_cage(original, data); })
                .and_then([&] { return refine(original, direction, knot, multiplicity, refined); })
                .and_then([&] {
                    auto description = description_of(refined, std::nullopt);
                    std::ranges::copy(data.dimensions.box_corners, std::span{description.box_corners}.begin());
                    return read_cage(refined, description, points, parameters);
                });
        },
        borrowed(definition),
        borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rasm_rhino_status rasm_rhino_cages_cage_surface_read(const rasm_rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface) noexcept {
    return boundary(
        borrowed(surface),
        [=](const rasm_rhino_cage_definition& data) {
            ON_NurbsCage cage;
            return require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(parameter), Refusal::out_of_range)
                .and_then([&] { return build_cage(cage, data); })
                .and_then([&] { return require(cage.Domain(direction).Includes(parameter), Refusal::out_of_range); })
                .and_then([&] { return adopt(std::unique_ptr<ON_Geometry>{cage.IsoSurface(direction, parameter)}); });
        },
        borrowed(definition));
}

extern "C" rasm_rhino_status rasm_rhino_cages_morph_control_create(
    const rasm_rhino_control_definition* definition, const rasm_rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return boundary(
        borrowed(control),
        [=](const rasm_rhino_control_definition& data) { return elements_of(localizers, count).and_then([&](std::span<const rasm_rhino_localizer> rows) { return create_control(data, rows); }); },
        borrowed(definition));
}

}
