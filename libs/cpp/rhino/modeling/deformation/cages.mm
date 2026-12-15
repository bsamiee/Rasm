#include "rhino/modeling/deformation/cages.h"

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
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/modeling/deformation/cages.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto corners = std::to_array<std::array<double, 3>>({{0.0, 0.0, 0.0}, {1.0, 0.0, 0.0}, {1.0, 1.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.0}, {1.0, 0.0, 1.0}, {1.0, 1.0, 1.0}, {0.0, 1.0, 1.0}});
constexpr auto axes = std::array{0, 1, 2};
constexpr std::size_t coordinates_per_point = sizeof(ON_4dPoint) / sizeof(double);

// --- [MODELS] --------------------------------------------------------------------------

struct Lattice {
    rasm_rhino_cage dimensions;
    std::span<const double> points;
    std::vector<double> knots;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIMENSIONS]

auto counts_of(const ON_NurbsCage& cage) -> std::array<int, 3> { return {cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)}; }

auto capacity_of(std::array<int, 3> counts) -> std::expected<int, values::Rhino_error> {
    int capacity{coordinates_per_point};
    return ckd_mul(&capacity, capacity, counts[0]) || ckd_mul(&capacity, capacity, counts[1]) || ckd_mul(&capacity, capacity, counts[2]) ? std::unexpected{values::Rhino_error::out_of_range}
                                                                                                                                         : std::expected<int, values::Rhino_error>{capacity};
}

auto knot_offsets(const rasm_rhino_cage& dimensions) -> std::array<std::size_t, axes.size() + 1U> {
    const auto knots = [&dimensions](std::size_t axis) { return static_cast<std::size_t>(ON_KnotCount(std::span{dimensions.order}[axis], std::span{dimensions.cv_count}[axis])); };
    return {0U, knots(0), knots(0) + knots(1), knots(0) + knots(1) + knots(2)};
}

auto grid_of(std::array<int, 3> counts, int index) -> std::array<int, 3> { return {index / counts[2] / counts[1], (index / counts[2]) % counts[1], index % counts[2]}; }

auto grid_point(const ON_NurbsCage& cage, std::array<int, 3> at) -> ON_4dPoint {
    ON_4dPoint point{ON_4dPoint::Nan};
    return cage.GetCV(at[0], at[1], at[2], point) ? point : ON_4dPoint::Nan;
}

auto check_dimensions(const rasm_rhino_cage& dimensions) -> std::expected<void, values::Rhino_error> {
    const auto counts = std::to_array(dimensions.cv_count);
    const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
    return capacity_of(counts).and_then([&](int) {
        return values::require(
            std::ranges::min(dimensions.order) >= 2 && std::ranges::equal(dimensions.order, counts, std::ranges::less_equal{}) && frame.IsValid() && frame.IsAffine(), values::Rhino_error::invalid);
    });
}

auto description_of(const ON_NurbsCage& cage, std::optional<const ON_Xform&> world_to_parameter) -> rasm_rhino_cage {
    const auto counts = counts_of(cage);
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    const auto parameter_to_world = world_to_parameter.and_then([](ON_Xform inverse) { return inverse.Invert() ? std::optional{inverse} : std::nullopt; });
    const auto grid_frame = [&] {
        const ON_3dPoint origin{grid_point(cage, {0, 0, 0})};
        const auto end = [&](std::array<int, 3> last) { return ON_3dPoint{grid_point(cage, last)} - origin; };
        return ON_Xform{origin, end({counts[0] - 1, 0, 0}), end({0, counts[1] - 1, 0}), end({0, 0, counts[2] - 1})};
    };
    const auto rest_frame = [&](const ON_Xform& rest) {
        const auto shift = ON_Xform::TranslationTransformation(domains[0].Min(), domains[1].Min(), domains[2].Min());
        return rest * shift * ON_Xform::DiagonalTransformation(domains[0].Length(), domains[1].Length(), domains[2].Length());
    };
    return {
        .unit_to_world = std::bit_cast<rasm_rhino_xform>(parameter_to_world ? rest_frame(*parameter_to_world) : grid_frame()),
        .order = {cage.Order(0), cage.Order(1), cage.Order(2)},
        .cv_count = {counts[0], counts[1], counts[2]},
        .rational = cage.IsRational(),
        .reserved = {}
    };
}

// --- [LATTICES]

auto weights_of(std::span<const double> points) {
    return std::views::indices(points.size() / coordinates_per_point) | std::views::transform([points](std::size_t index) { return points[(index + 1U) * coordinates_per_point - 1U]; });
}

auto check_points(std::span<const double> points) -> std::expected<void, values::Rhino_error> {
    return values::require(
        std::transform_reduce(points.begin(), points.end(), true, std::bit_and<bool>{}, [](double value) static { return ON_IS_VALID(value); }) && !std::ranges::contains(weights_of(points), 0.0),
        values::Rhino_error::invalid);
}

auto lattice_of(const rasm_rhino_cage& dimensions, std::span<const double> points, std::span<const double> knots) -> std::expected<Lattice, values::Rhino_error> {
    const auto offsets = knot_offsets(dimensions);
    const auto order = std::to_array(dimensions.order);
    const auto counts = std::to_array(dimensions.cv_count);
    return capacity_of(counts)
        .and_then([&](int capacity) { return values::require(std::cmp_equal(points.size(), capacity) && (knots.empty() || knots.size() == offsets.back()), values::Rhino_error::mismatched); })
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
            return values::require(std::ranges::all_of(std::views::indices(axes.size()), valid_axis), values::Rhino_error::invalid).transform([&] { return std::move(lattice); });
        });
}

auto write_lattice(ON_NurbsCage& cage, const Lattice& lattice) -> std::expected<void, values::Rhino_error> {
    const auto [order0, order1, order2] = std::to_array(lattice.dimensions.order);
    const auto counts = std::to_array(lattice.dimensions.cv_count);
    return values::require(cage.Create(3, lattice.dimensions.rational, order0, order1, order2, counts[0], counts[1], counts[2]), values::Rhino_error::out_of_memory)
        .and_then([&] {
            return values::require(std::ranges::all_of(std::views::indices(cage.CVCount()),
                                       [&](int index) {
                                           const auto [at_u, at_v, at_w] = grid_of(counts, index);
                                           return cage.SetCV(at_u, at_v, at_w, ON_4dPoint{lattice.points.subspan(static_cast<std::size_t>(index) * coordinates_per_point).data()});
                                       }),
                values::Rhino_error::failed);
        })
        .transform([&] {
            const auto offsets = knot_offsets(lattice.dimensions);
            std::ranges::for_each(std::views::zip(std::span{cage.m_knot}, offsets, offsets | std::views::drop(1)), [&](const auto& axis) {
                const auto& [knots, first, last] = axis;
                std::ranges::copy(std::span{lattice.knots}.subspan(first, last - first), knots);
            });
        });
}

auto read_cage(const ON_NurbsCage& cage, rasm_rhino_cage description, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots) -> std::expected<rasm_rhino_cage, values::Rhino_error> {
    const auto counts = counts_of(cage);
    return capacity_of(counts).and_then([&](int capacity) {
        ON_SimpleArray<double> points;
        ON_SimpleArray<double> parameters;
        return values::require(points.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(knot_offsets(description).back()), values::Rhino_error::out_of_memory).transform([&] {
            points.SetCount(capacity);
            const auto read = std::views::counted(points.Array(), capacity);
            std::ranges::for_each(std::views::indices(cage.CVCount()), [&](int index) {
                const ON_4dPoint control = grid_point(cage, grid_of(counts, index));
                std::ranges::copy(std::array{control.x, control.y, control.z, control.w}, read.subspan(static_cast<std::size_t>(index) * coordinates_per_point).begin());
            });
            std::ranges::for_each(std::views::zip(axes, std::span{cage.m_knot}), [&](const auto& axis) { parameters.Append(cage.KnotCount(std::get<0>(axis)), std::get<1>(axis)); });
            coordinates = std::move(points);
            knots = std::move(parameters);
            return description;
        });
    });
}

auto refine(const Lattice& lattice, std::size_t axis, double knot, int multiplicity, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots)
    -> std::expected<rasm_rhino_cage, values::Rhino_error> {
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
    return values::require(domain.Includes(knot, true) && multiplicity > 0 && multiplicity < order, values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(count <= std::numeric_limits<int>::max() - multiplicity, values::Rhino_error::out_of_range); })
        .and_then([&] { return capacity_of(std::to_array(enlarged(multiplicity).cv_count)); })
        .and_then([&](int capacity) {
            ON_SimpleArray<double> points;
            ON_SimpleArray<double> parameters;
            const auto slice = static_cast<std::size_t>(width) * static_cast<std::size_t>(count);
            const auto refined = static_cast<std::size_t>(width) * static_cast<std::size_t>(count + needed);
            const auto slices = lattice.points.size() / slice;
            return values::require(
                points.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(lattice.knots.size() + static_cast<std::size_t>(needed)), values::Rhino_error::out_of_memory)
                .and_then([&] {
                    const auto written = std::views::counted(points.Array(), capacity);
                    std::vector<double> inserted(along.size() + static_cast<std::size_t>(multiplicity));
                    const bool complete = std::ranges::all_of(std::views::indices(slices), [&](std::size_t index) {
                        const auto block = written.subspan(index * refined);
                        std::ranges::copy(along, inserted.begin());
                        std::ranges::copy(lattice.points.subspan(index * slice, slice), block.begin());
                        return needed == 0 || ON_InsertKnot(knot, multiplicity, width, order, count, width, block.data(), inserted.data(), nullptr) == needed;
                    });
                    points.SetCount(static_cast<int>(slices * refined));
                    parameters.Append(static_cast<int>(offsets[axis]), lattice.knots.data());
                    parameters.Append(static_cast<int>(along.size()) + needed, inserted.data());
                    parameters.Append(static_cast<int>(offsets.back() - offsets[axis + 1U]), std::span{lattice.knots}.subspan(offsets[axis + 1U]).data());
                    return values::require(complete, values::Rhino_error::declined).and_then([&] { return check_points(written.first(slices * refined)); });
                })
                .transform([&] {
                    coordinates = std::move(points);
                    knots = std::move(parameters);
                    return enlarged(needed);
                });
        });
}

// --- [VOLUMES]

auto localizer_archive(std::optional<const ON_MorphControl&> control) -> std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error> {
    const auto write = [](const ON_MorphControl& shape) {
        ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        const auto& rows = shape.m_localizers;
        return values::require(archive.WriteInt(rows.Count()) && std::ranges::all_of(rows, [&](const ON_Localizer& row) { return row.Write(archive); }), values::Rhino_error::failed)
            .and_then([&] { return values::elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
            .and_then([](std::span<const std::uint8_t> bytes) { return values::simple_array_of(bytes); });
    };
    return control && control->m_localizers.Count() != 0 ? write(*control) : std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error>{};
}

auto read_volume(const ON_Geometry& geometry, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots, std::optional<ON_SimpleArray<std::uint8_t>&> localizers)
    -> std::expected<rasm_rhino_cage, values::Rhino_error> {
    const auto control = values::borrowed(ON_MorphControl::Cast(&geometry));
    const auto volume =
        control
            ? values::require(std::cmp_equal(control->m_varient, std::to_underlying(Control_kind::cage)), values::Rhino_error::mismatched).transform([&] { return std::cref(control->m_nurbs_cage); })
            : values::as<ON_NurbsCage>(geometry);
    const auto check_cage = [](const ON_NurbsCage& cage) { return values::require(cage.Dimension() == 3 && cage.IsValid(), values::Rhino_error::invalid).transform([&] { return std::cref(cage); }); };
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
        auto archive = localizers ? localizer_archive(control) : std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error>{};
        return std::move(archive).and_then([&](ON_SimpleArray<std::uint8_t> bytes) {
            return read_cage(cage, description_of(cage, transform), points, knots).transform([&](rasm_rhino_cage description) { return publish(std::move(bytes), description); });
        });
    });
}

// --- [CONSTRUCTION]

auto rest_transform(const ON_NurbsCage& cage, const rasm_rhino_cage& definition) -> std::expected<ON_Xform, values::Rhino_error> {
    const auto frame = std::bit_cast<ON_Xform>(definition.unit_to_world);
    const auto origin = frame * ON_3dPoint::Origin;
    const std::array dimensions{frame * ON_3dVector::XAxis, frame * ON_3dVector::YAxis, frame * ON_3dVector::ZAxis};
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    return values::require(frame.Rank() == 1 + std::ranges::count_if(dimensions, [](const ON_3dVector& axis) static { return !axis.IsZero(); }), values::Rhino_error::invalid).and_then([&] {
        const auto span = [&](std::size_t axis) { return dimensions[axis].IsZero() ? 0.0 : domains[axis].Length(); };
        const auto scale = ON_Xform::DiagonalTransformation(span(0), span(1), span(2));
        const auto shift = ON_Xform::TranslationTransformation(domains[0].Min(), domains[1].Min(), domains[2].Min());
        const auto basis = ON_Xform{ON_3dPoint::Origin, dimensions[0], dimensions[1], dimensions[2]};
        return values::check(shift * scale * basis.Inverse() * ON_Xform::TranslationTransformation(ON_3dPoint::Origin - origin));
    });
}

auto build_cage(ON_NurbsCage& cage, const rasm_rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    const auto& dimensions = definition.dimensions;
    const auto create_rest = [&] {
        const auto [order0, order1, order2] = std::to_array(dimensions.order);
        const auto [count0, count1, count2] = std::to_array(dimensions.cv_count);
        const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
        const auto box = std::apply([&frame](const auto&... corner) { return std::array{frame * ON_3dPoint{corner.data()}...}; }, corners);
        return values::require(cage.Create(box.data(), order0, order1, order2, count0, count1, count2) && (!dimensions.rational || cage.MakeRational()), values::Rhino_error::out_of_memory);
    };
    return check_dimensions(dimensions)
        .and_then([&] {
            return values::build_from(
                [&](std::span<const double> points, std::span<const double> knots) {
                    return points.empty() ? values::require(knots.empty(), values::Rhino_error::mismatched).and_then(create_rest)
                                          : lattice_of(dimensions, points, knots).and_then([&](const Lattice& lattice) { return write_lattice(cage, lattice); });
                },
                values::elements_of(definition.homogeneous_points, definition.coordinate_count),
                values::elements_of(definition.knots, definition.knot_count));
        })
        .and_then([&] { return values::require(cage.IsValid(), values::Rhino_error::invalid); });
}

auto inherited_localizers(ON_MorphControl& control, std::span<const std::uint8_t> bytes) -> std::expected<void, values::Rhino_error> {
    const auto read = [&] {
        ON_Read3dmBufferArchive archive{bytes.size(), bytes.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        int count{};
        return values::require(archive.ReadInt(&count) && count >= 0 && std::cmp_less_equal(count, bytes.size()) && (count == 0 || control.m_localizers.Reserve(static_cast<std::size_t>(count))),
            values::Rhino_error::invalid)
            .and_then([&] {
                return values::require(
                    std::ranges::all_of(std::views::indices(count), [&](int) { return control.m_localizers.AppendNew().Read(archive); }) && archive.AtEnd(), values::Rhino_error::invalid);
            });
    };
    return bytes.empty() ? std::expected<void, values::Rhino_error>{} : read();
}

// --- [CONTROLS]

auto add_localizer(ON_MorphControl& control, const rasm_rhino_localizer& localizer) -> std::expected<void, values::Rhino_error> {
    const auto& [kind, _, support, falloff, shape] = localizer;
    const auto add = [&] {
        return values::visit_enumerator(kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_control>) -> std::expected<bool, values::Rhino_error> { return control.AddControlLocalizer(support, falloff); },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_sphere>) -> std::expected<bool, values::Rhino_error> {
                    return values::point_of(shape.center).transform([&](ON_3dPoint point) { return control.AddSphereLocalizer(point, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_cylinder>) -> std::expected<bool, values::Rhino_error> {
                    return values::line_of(shape.axis).transform([&](ON_Line axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_box>) -> std::expected<bool, values::Rhino_error> {
                    return values::check(std::bit_cast<ON_BoundingBox>(shape.box)).transform([&](ON_BoundingBox box) { return control.AddBoxLocalizer(box, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_plane>) -> std::expected<bool, values::Rhino_error> {
                    return values::plane_of(shape.plane).transform([&](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_convex>) -> std::expected<bool, values::Rhino_error> {
                    return values::elements_of(shape.convex.planes, shape.convex.count)
                        .and_then([](std::span<const rasm_rhino_plane> planes) { return values::traverse(planes, values::plane_of); })
                        .and_then([](const std::vector<ON_Plane>& planes) { return values::simple_array_of(planes); })
                        .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
                }
            });
    };
    return values::require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), values::Rhino_error::invalid)
        .and_then(add)
        .and_then([](bool accepted) static { return values::require(accepted, values::Rhino_error::invalid); });
}

auto shape_volume(ON_MorphControl& control, const rasm_rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    control.m_varient = std::to_underlying(Control_kind::cage);
    return build_cage(control.m_nurbs_cage, definition)
        .and_then([&] { return rest_transform(control.m_nurbs_cage, definition.dimensions); })
        .transform([&control](ON_Xform transform) { control.m_nurbs_cage0 = transform; })
        .and_then([&] { return values::elements_of(definition.localizers, definition.localizer_size); })
        .and_then([&](std::span<const std::uint8_t> bytes) { return inherited_localizers(control, bytes); });
}

auto shape_control(ON_MorphControl& control, const rasm_rhino_control_definition& definition) -> std::expected<void, values::Rhino_error> {
    const auto& geometry = definition.geometry;
    return values::visit_enumerator(definition.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_control_kind_cage>) -> std::expected<void, values::Rhino_error> { return shape_volume(control, geometry.cage); },
            [&](magic_enum::enum_constant<rasm_rhino_control_kind_curves>) -> std::expected<void, values::Rhino_error> {
                return values::build_from(
                    [&](const ON_NurbsCurve& origin, const ON_NurbsCurve& target) {
                        control.m_varient = std::to_underlying(Control_kind::curves);
                        control.m_nurbs_curve0 = origin;
                        control.m_nurbs_curve = target;
                        control.m_nurbs_curve_domain = origin.Domain();
                        return values::require(control.IsValid(), values::Rhino_error::invalid);
                    },
                    values::as<ON_NurbsCurve>(geometry.pair.origin),
                    values::as<ON_NurbsCurve>(geometry.pair.target));
            },
            [&](magic_enum::enum_constant<rasm_rhino_control_kind_surfaces>) -> std::expected<void, values::Rhino_error> {
                return values::build_from(
                    [&](const ON_Surface& origin, const ON_Surface& target) {
                        control.m_varient = std::to_underlying(Control_kind::surfaces);
                        const bool converted = origin.GetNurbForm(control.m_nurbs_surface0) != 0 && target.GetNurbForm(control.m_nurbs_surface) != 0;
                        std::ranges::transform(std::views::indices(int{std::extent_v<decltype(control.m_nurbs_surface_domain)>}), std::ranges::begin(control.m_nurbs_surface_domain), [&](int axis) {
                            return control.m_nurbs_surface0.Domain(axis);
                        });
                        return values::require(converted && control.IsValid(), values::Rhino_error::invalid);
                    },
                    values::as<ON_Surface>(geometry.pair.origin),
                    values::as<ON_Surface>(geometry.pair.target));
            }
        });
}

auto create_control(const rasm_rhino_control_definition& definition, std::span<const rasm_rhino_localizer> localizers) -> std::expected<std::unique_ptr<ON_MorphControl>, values::Rhino_error> {
    auto made = std::make_unique<ON_MorphControl>();
    return shape_control(*made, definition).and_then([&] { return values::each(localizers, [&](const rasm_rhino_localizer& row) { return add_localizer(*made, row); }); }).transform([&] {
        return std::move(made);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [CAGES]

extern "C" rasm_rhino_status rasm_rhino_cage_read(const void* geometry, rasm_rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [=](ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            const auto archive = values::borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(localizers));
            return values::as<ON_Geometry>(geometry).and_then([&](const ON_Geometry& lent) { return read_volume(lent, points, parameters, archive); });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rasm_rhino_status rasm_rhino_cage_refine(
    const rasm_rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rasm_rhino_cage* cage, void* homogeneous_points, void* knots) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [knot, direction, multiplicity](const rasm_rhino_cage_definition& data, ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            ON_SimpleArray<double> rest_points;
            ON_SimpleArray<double> rest_knots;
            const auto rest = [&] {
                ON_NurbsCage made;
                return build_cage(made, data).and_then([&] { return read_cage(made, data.dimensions, rest_points, rest_knots); }).and_then([&](const rasm_rhino_cage& dimensions) {
                    return lattice_of(dimensions, rest_points, rest_knots);
                });
            };
            return values::require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(knot), values::Rhino_error::out_of_range)
                .and_then([&] { return check_dimensions(data.dimensions); })
                .and_then([&] {
                    return values::build_from([&](std::span<const double> given, std::span<const double> spaced) { return given.empty() ? rest() : lattice_of(data.dimensions, given, spaced); },
                        values::elements_of(data.homogeneous_points, data.coordinate_count),
                        values::elements_of(data.knots, data.knot_count));
                })
                .and_then([&](const Lattice& lattice) { return refine(lattice, static_cast<std::size_t>(direction), knot, multiplicity, points, parameters); });
        },
        values::borrowed(definition),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rasm_rhino_status rasm_rhino_cage_section_create(const rasm_rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface) noexcept {
    return values::boundary(
        values::borrowed(surface),
        [=](const rasm_rhino_cage_definition& data) {
            ON_NurbsCage cage;
            return values::require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(parameter), values::Rhino_error::out_of_range)
                .and_then([&] { return build_cage(cage, data); })
                .and_then([&] { return values::require(cage.Domain(direction).Includes(parameter), values::Rhino_error::out_of_range); })
                .and_then([&] { return values::adopt(std::unique_ptr<ON_Geometry>{cage.IsoSurface(direction, parameter)}); });
        },
        values::borrowed(definition));
}

// --- [CONTROLS]

extern "C" rasm_rhino_status rasm_rhino_morph_control_create(
    const rasm_rhino_control_definition* definition, const rasm_rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return values::boundary(
        values::borrowed(control),
        [=](const rasm_rhino_control_definition& data) {
            return values::elements_of(localizers, count).and_then([&](std::span<const rasm_rhino_localizer> rows) { return create_control(data, rows); });
        },
        values::borrowed(definition));
}

}
