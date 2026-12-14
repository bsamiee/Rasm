#include "rhino/modeling/cages.h"

#include <magic_enum/magic_enum.hpp>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <numeric>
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
constexpr std::size_t coordinates_per_point = sizeof(ON_4dPoint) / sizeof(double);

// --- [MODELS] --------------------------------------------------------------------------

struct Lattice {
    rasm_rhino_cage dimensions;
    std::span<const double> points;
    std::vector<double> knots;
};

// --- [GEOMETRY] ------------------------------------------------------------------------

auto counts_of(const ON_NurbsCage& cage) -> std::array<int, 3> { return {cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)}; }

auto capacity_of(std::array<int, 3> counts) -> std::expected<int, Refusal> {
    int capacity{coordinates_per_point};
    return ckd_mul(&capacity, capacity, counts[0]) || ckd_mul(&capacity, capacity, counts[1]) || ckd_mul(&capacity, capacity, counts[2]) ? std::unexpected{Refusal::out_of_range}
                                                                                                                                         : std::expected<int, Refusal>{capacity};
}

auto knot_offsets(const rasm_rhino_cage& dimensions) -> std::array<std::size_t, axes.size() + 1U> {
    const auto knots = [order = std::to_array(dimensions.order), counts = std::to_array(dimensions.cv_count)](std::size_t axis) { return static_cast<std::size_t>(order[axis] + counts[axis] - 2); };
    return {0U, knots(0), knots(0) + knots(1), knots(0) + knots(1) + knots(2)};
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

auto weights_of(std::span<const double> points) {
    return std::views::indices(points.size() / coordinates_per_point) | std::views::transform([points](std::size_t index) { return points[(index + 1U) * coordinates_per_point - 1U]; });
}

auto check_points(std::span<const double> points) -> std::expected<void, Refusal> {
    return require(
        std::transform_reduce(points.begin(), points.end(), true, std::bit_and<bool>{}, [](double value) static { return ON_IS_VALID(value); }) && !std::ranges::contains(weights_of(points), 0.0),
        Refusal::invalid);
}

auto check_dimensions(const rasm_rhino_cage& dimensions) -> std::expected<void, Refusal> {
    const auto counts = std::to_array(dimensions.cv_count);
    return capacity_of(counts).and_then([&](int) {
        return require(std::ranges::min(dimensions.order) >= 2 && std::ranges::equal(dimensions.order, counts, std::ranges::less_equal{})
                           && std::ranges::all_of(std::bit_cast<std::array<ON_3dPoint, corners.size()>>(dimensions.box_corners), &ON_3dPoint::IsValid),
            Refusal::invalid);
    });
}

auto lattice_of(const rasm_rhino_cage& dimensions, std::span<const double> points, std::span<const double> knots) -> std::expected<Lattice, Refusal> {
    const auto offsets = knot_offsets(dimensions);
    const auto order = std::to_array(dimensions.order);
    const auto counts = std::to_array(dimensions.cv_count);
    return capacity_of(counts)
        .and_then([&](int capacity) { return require(std::cmp_equal(points.size(), capacity) && (knots.empty() || knots.size() == offsets.back()), Refusal::mismatched); })
        .and_then([&] { return check_points(points); })
        .and_then([&] {
            Lattice lattice{.dimensions = dimensions, .points = points, .knots{std::from_range, knots}};
            lattice.knots.resize(offsets.back());
            lattice.dimensions.rational =
                dimensions.rational || std::ranges::any_of(weights_of(points), [](double weight) static { return std::bit_cast<std::uint64_t>(weight) != std::bit_cast<std::uint64_t>(1.0); });
            const auto valid_axis = [&](std::size_t axis) {
                auto* const along = std::span{lattice.knots}.subspan(offsets[axis]).data();
                return (!knots.empty() || (ON_MakeClampedUniformKnotVector(order[axis], counts[axis], along) && ON_SetKnotVectorDomain(order[axis], counts[axis], along, 0.0, 1.0)))
                       && ON_IsValidKnotVector(order[axis], counts[axis], along);
            };
            return require(std::ranges::all_of(std::views::indices(axes.size()), valid_axis), Refusal::invalid).transform([&] { return std::move(lattice); });
        });
}

auto write_lattice(ON_NurbsCage& cage, const Lattice& lattice) -> std::expected<void, Refusal> {
    const auto [order0, order1, order2] = std::to_array(lattice.dimensions.order);
    const auto [count0, count1, count2] = std::to_array(lattice.dimensions.cv_count);
    return require(cage.Create(3, lattice.dimensions.rational, order0, order1, order2, count0, count1, count2), Refusal::out_of_memory).transform([&] {
        const auto size = static_cast<std::size_t>(cage.CVSize());
        const auto written = std::span{cage.m_cv, static_cast<std::size_t>(cage.CVCount()) * size};
        std::ranges::for_each(std::views::indices(static_cast<std::size_t>(cage.CVCount())),
            [&](std::size_t index) { std::ranges::copy(lattice.points.subspan(index * coordinates_per_point, size), written.subspan(index * size).begin()); });
        const auto offsets = knot_offsets(lattice.dimensions);
        std::ranges::for_each(std::views::zip(std::span{cage.m_knot}, offsets, offsets | std::views::drop(1)), [&](const auto& axis) {
            const auto& [knots, first, last] = axis;
            std::ranges::copy(std::span{lattice.knots}.subspan(first, last - first), knots);
        });
    });
}

auto build_cage(ON_NurbsCage& cage, const rasm_rhino_cage_definition& definition) -> std::expected<void, Refusal> {
    const auto& dimensions = definition.dimensions;
    const auto create_rest = [&] {
        const auto [order0, order1, order2] = std::to_array(dimensions.order);
        const auto [count0, count1, count2] = std::to_array(dimensions.cv_count);
        const auto box = std::bit_cast<std::array<ON_3dPoint, corners.size()>>(dimensions.box_corners);
        return require(cage.Create(box.data(), order0, order1, order2, count0, count1, count2) && (!dimensions.rational || cage.MakeRational()), Refusal::out_of_memory);
    };
    return check_dimensions(dimensions)
        .and_then([&] {
            return build_from(
                [&](std::span<const double> points, std::span<const double> knots) {
                    return points.empty() ? require(knots.empty(), Refusal::mismatched).and_then(create_rest)
                                          : lattice_of(dimensions, points, knots).and_then([&](const Lattice& lattice) { return write_lattice(cage, lattice); });
                },
                elements_of(definition.homogeneous_points, definition.coordinate_count),
                elements_of(definition.knots, definition.knot_count));
        })
        .and_then([&] { return require(cage.IsValid(), Refusal::invalid); });
}

auto read_cage(const ON_NurbsCage& cage, rasm_rhino_cage description, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots) -> std::expected<rasm_rhino_cage, Refusal> {
    const auto counts = counts_of(cage);
    return capacity_of(counts).and_then([&](int capacity) {
        ON_SimpleArray<double> values;
        ON_SimpleArray<double> parameters;
        return require(values.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(knot_offsets(description).back()), Refusal::out_of_memory).transform([&] {
            const auto strides = std::to_array(cage.m_cv_stride);
            values.SetCount(capacity);
            const auto read = std::span{values.Array(), static_cast<std::size_t>(capacity)};
            std::ranges::for_each(std::views::indices(cage.CVCount()), [&](int index) {
                const auto offset = index / counts[2] / counts[1] * strides[0] + (index / counts[2]) % counts[1] * strides[1] + index % counts[2] * strides[2];
                const auto cv = std::span{std::next(cage.m_cv, offset), static_cast<std::size_t>(cage.m_is_rat ? 4 : 3)};
                std::ranges::copy(std::array{cv[0], cv[1], cv[2], cage.m_is_rat ? cv[3] : 1.0}, read.subspan(static_cast<std::size_t>(index) * coordinates_per_point).begin());
            });
            std::ranges::for_each(std::views::zip(axes, std::span{cage.m_knot}), [&](const auto& axis) { parameters.Append(cage.KnotCount(std::get<0>(axis)), std::get<1>(axis)); });
            coordinates = std::move(values);
            knots = std::move(parameters);
            return description;
        });
    });
}

auto refine(const Lattice& lattice, std::size_t axis, double knot, int multiplicity, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots) -> std::expected<rasm_rhino_cage, Refusal> {
    const auto offsets = knot_offsets(lattice.dimensions);
    const auto along = std::span{lattice.knots}.subspan(offsets[axis], offsets[axis + 1U] - offsets[axis]);
    const auto counts = std::to_array(lattice.dimensions.cv_count);
    const int order = std::to_array(lattice.dimensions.order)[axis];
    const int count = counts[axis];
    const int needed = std::max(multiplicity - static_cast<int>(std::ranges::count(along, knot)), 0);
    const int width = std::ranges::fold_left(counts | std::views::drop(axis + 1U), static_cast<int>(coordinates_per_point), std::multiplies{});
    const ON_Interval domain{along[static_cast<std::size_t>(order) - 2U], along[static_cast<std::size_t>(count) - 1U]};
    const auto enlarged = [&](int added) {
        auto cage = lattice.dimensions;
        std::span{cage.cv_count}[axis] += added;
        return cage;
    };
    return require(domain.Includes(knot, true) && multiplicity > 0 && multiplicity < order, Refusal::out_of_range)
        .and_then([&] { return require(count <= std::numeric_limits<int>::max() - multiplicity, Refusal::out_of_range); })
        .and_then([&] { return capacity_of(std::to_array(enlarged(multiplicity).cv_count)); })
        .and_then([&](int capacity) {
            ON_SimpleArray<double> values;
            ON_SimpleArray<double> parameters;
            const auto slice = static_cast<std::size_t>(width) * static_cast<std::size_t>(count);
            const auto refined = static_cast<std::size_t>(width) * static_cast<std::size_t>(count + needed);
            const auto slices = lattice.points.size() / slice;
            return require(values.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(lattice.knots.size() + static_cast<std::size_t>(needed)), Refusal::out_of_memory)
                .and_then([&] {
                    const auto written = std::span{values.Array(), static_cast<std::size_t>(capacity)};
                    std::vector<double> inserted(along.size() + static_cast<std::size_t>(multiplicity));
                    const bool complete = std::ranges::all_of(std::views::indices(slices), [&](std::size_t index) {
                        const auto block = written.subspan(index * refined);
                        std::ranges::copy(along, inserted.begin());
                        std::ranges::copy(lattice.points.subspan(index * slice, slice), block.begin());
                        return needed == 0 || ON_InsertKnot(knot, multiplicity, width, order, count, width, block.data(), inserted.data(), nullptr) == needed;
                    });
                    values.SetCount(static_cast<int>(slices * refined));
                    parameters.Append(static_cast<int>(offsets[axis]), lattice.knots.data());
                    parameters.Append(static_cast<int>(along.size()) + needed, inserted.data());
                    parameters.Append(static_cast<int>(offsets.back() - offsets[axis + 1U]), std::span{lattice.knots}.subspan(offsets[axis + 1U]).data());
                    return require(complete, Refusal::declined).and_then([&] { return check_points(written.first(slices * refined)); });
                })
                .transform([&] {
                    coordinates = std::move(values);
                    knots = std::move(parameters);
                    return enlarged(needed);
                });
        });
}

// --- [CONTROLS] ------------------------------------------------------------------------

constexpr Correspondence localizer_shapes{
    Row{
        .encoded = rasm_rhino_localizer_kind_control,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_localizer_shape&, double support, double falloff) static -> std::expected<bool, Refusal> {
            return control.AddControlLocalizer(support, falloff);
        },
    },
    Row{
        .encoded = rasm_rhino_localizer_kind_sphere,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_localizer_shape& shape, double support, double falloff) static -> std::expected<bool, Refusal> {
            return point_of(shape.center).transform([&](ON_3dPoint point) { return control.AddSphereLocalizer(point, support, falloff); });
        },
    },
    Row{
        .encoded = rasm_rhino_localizer_kind_cylinder,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_localizer_shape& shape, double support, double falloff) static -> std::expected<bool, Refusal> {
            return line_of(shape.axis).transform([&](ON_Line axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
        },
    },
    Row{
        .encoded = rasm_rhino_localizer_kind_box,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_localizer_shape& shape, double support, double falloff) static -> std::expected<bool, Refusal> {
            return check(std::bit_cast<ON_BoundingBox>(shape.box)).transform([&](ON_BoundingBox box) { return control.AddBoxLocalizer(box, support, falloff); });
        },
    },
    Row{
        .encoded = rasm_rhino_localizer_kind_plane,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_localizer_shape& shape, double support, double falloff) static -> std::expected<bool, Refusal> {
            return plane_of(shape.plane).transform([&](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
        },
    },
    Row{
        .encoded = rasm_rhino_localizer_kind_convex,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_localizer_shape& shape, double support, double falloff) static -> std::expected<bool, Refusal> {
            return elements_of(shape.convex.planes, shape.convex.count)
                .and_then([](std::span<const rasm_rhino_plane> planes) { return decode_each(planes, plane_of); })
                .and_then([](const std::vector<ON_Plane>& planes) { return simple_array_of(planes); })
                .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
        },
    },
};

static_assert(localizer_shapes.rows.size() == magic_enum::enum_count<rasm_rhino_localizer_kind>());

auto add_localizer(ON_MorphControl& control, const rasm_rhino_localizer& localizer) -> std::expected<void, Refusal> {
    const auto support = localizer.support_distance;
    const auto falloff = localizer.falloff_distance;
    return require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), Refusal::invalid)
        .and_then([&] { return localizer_shapes.decode(localizer.kind); })
        .and_then([&](auto add) { return add(control, localizer.shape, support, falloff); })
        .and_then([](bool accepted) { return require(accepted, Refusal::invalid); });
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

constexpr Correspondence control_shapes{
    Row{
        .encoded = rasm_rhino_control_kind_cage,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_control_geometry& geometry) static { return shape_volume(control, geometry.cage); },
    },
    Row{
        .encoded = rasm_rhino_control_kind_curves,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_control_geometry& geometry) static -> std::expected<void, Refusal> {
            return build_from(
                [&](const ON_NurbsCurve& origin, const ON_NurbsCurve& target) {
                    control.m_varient = std::to_underlying(Control_kind::curves);
                    control.m_nurbs_curve0 = origin;
                    control.m_nurbs_curve = target;
                    control.m_nurbs_curve_domain = origin.Domain();
                    return require(control.IsValid(), Refusal::invalid);
                },
                geometry_of<ON_NurbsCurve>(geometry.pair.origin),
                geometry_of<ON_NurbsCurve>(geometry.pair.target));
        },
    },
    Row{
        .encoded = rasm_rhino_control_kind_surfaces,
        .decoded = +[](ON_MorphControl& control, const rasm_rhino_control_geometry& geometry) static -> std::expected<void, Refusal> {
            return build_from(
                [&](const ON_Surface& origin, const ON_Surface& target) {
                    control.m_varient = std::to_underlying(Control_kind::surfaces);
                    const bool converted = origin.GetNurbForm(control.m_nurbs_surface0) != 0 && target.GetNurbForm(control.m_nurbs_surface) != 0;
                    std::ranges::transform(axes | std::views::take(2), std::span{control.m_nurbs_surface_domain}.begin(), [&](int axis) { return control.m_nurbs_surface0.Domain(axis); });
                    return require(converted && control.IsValid(), Refusal::invalid);
                },
                geometry_of<ON_Surface>(geometry.pair.origin),
                geometry_of<ON_Surface>(geometry.pair.target));
        },
    },
};

static_assert(control_shapes.rows.size() == magic_enum::enum_count<rasm_rhino_control_kind>());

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
    return control_shapes.decode(definition.kind)
        .and_then([&](auto shape) { return shape(*made, definition.geometry); })
        .and_then([&] { return try_for_each(localizers, [&](const rasm_rhino_localizer& row) { return add_localizer(*made, row); }); })
        .transform([&] { return std::move(made); });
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
        [=](const rasm_rhino_cage_definition& data, ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            ON_SimpleArray<double> rest_points;
            ON_SimpleArray<double> rest_knots;
            const auto rest = [&] {
                ON_NurbsCage made;
                return build_cage(made, data).and_then([&] { return read_cage(made, data.dimensions, rest_points, rest_knots); }).and_then([&](const rasm_rhino_cage& dimensions) {
                    return lattice_of(dimensions, rest_points, rest_knots);
                });
            };
            return require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(knot), Refusal::out_of_range)
                .and_then([&] { return check_dimensions(data.dimensions); })
                .and_then([&] {
                    return build_from([&](std::span<const double> given, std::span<const double> spaced) { return given.empty() ? rest() : lattice_of(data.dimensions, given, spaced); },
                        elements_of(data.homogeneous_points, data.coordinate_count),
                        elements_of(data.knots, data.knot_count));
                })
                .and_then([&](const Lattice& lattice) { return refine(lattice, static_cast<std::size_t>(direction), knot, multiplicity, points, parameters); });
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
