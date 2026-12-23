#include "rhino/modeling/deformation/cages.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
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
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto axes = std::views::indices(std::extent_v<decltype(rhino_cage::cv_count)>);
constexpr std::size_t coordinates_per_point = sizeof(ON_4dPoint) / sizeof(double);

// --- [TYPES] ---------------------------------------------------------------------------

struct Lattice {
    rhino_cage dimensions;
    std::span<const double> points;
    std::span<const double> knots;
    std::array<std::size_t, axes.size() + 1U> offsets;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LATTICES]

auto knot_offsets(const rhino_cage& dimensions) -> std::array<std::size_t, axes.size() + 1U> {
    const auto counts = std::views::zip_transform([](int order, int count) static { return static_cast<std::size_t>(ON_KnotCount(order, count)); }, dimensions.order, dimensions.cv_count);
    std::array<std::size_t, axes.size() + 1U> offsets{};
    std::inclusive_scan(counts.begin(), counts.end(), std::span{offsets}.last(axes.size()).begin());
    return offsets;
}

auto transfer_points(auto& cage, auto coordinates, auto copy, auto visit) -> std::expected<void, values::Rhino_error> {
    const auto& [_, s, t] = cage.m_cv_count;
    const auto& [r_stride, s_stride, t_stride] = cage.m_cv_stride;
    const bool packed = cage.IsRational() && t_stride == int{coordinates_per_point} && s_stride == t * t_stride && r_stride == s * s_stride;
    const auto contiguous = [&] {
        copy(std::views::counted(cage.m_cv, std::ranges::ssize(coordinates)), coordinates);
        return std::expected<void, values::Rhino_error>{};
    };
    const auto strided = [&] {
        return values::each(std::views::indices(cage.CVCount()), [&](int index) {
            const auto point = coordinates.subspan(static_cast<std::size_t>(index) * coordinates_per_point);
            return values::require(visit(index / (s * t), index / t % s, index % t, ON::homogeneous_rational, point.data()), values::Rhino_error::failed);
        });
    };
    return packed ? contiguous() : strided();
}

auto description_of(const ON_NurbsCage& cage, std::optional<const ON_Xform&> world_to_parameter) -> rhino_cage {
    const auto& [r, s, t] = cage.m_cv_count;
    const auto grid_frame = [&] {
        const auto point_at = [&](int column, int row, int layer) {
            ON_3dPoint point;
            return cage.GetCV(column, row, layer, point) ? point : ON_3dPoint::NanPoint;
        };
        const auto origin = point_at(0, 0, 0);
        return ON_Xform{origin, point_at(r - 1, 0, 0) - origin, point_at(0, s - 1, 0) - origin, point_at(0, 0, t - 1) - origin};
    };
    const auto rest_frame = [&](const ON_Xform& map) {
        const ON_3dPoint minimum{cage.Domain(0).Min(), cage.Domain(1).Min(), cage.Domain(2).Min()};
        const auto domain_map = [&](const ON_3dPoint& origin, const auto& extent) {
            return ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(extent(0), extent(1), extent(2));
        };
        ON_Xform linear;
        ON_3dVector offset;
        const auto section = [&] {
            const auto extent = [&](int axis) {
                const auto row = std::span{std::span{linear.m_xform}[static_cast<std::size_t>(axis)]};
                return ON_3dVector{row.data()}.IsZero() ? 0.0 : cage.Domain(axis).Length();
            };
            return linear.Inverse() * domain_map(minimum - offset, extent);
        };
        const auto projective = [&] {
            auto inverse = map;
            return inverse.Invert() ? inverse * domain_map(minimum, [&](int axis) { return cage.Domain(axis).Length(); }) : grid_frame();
        };
        return map.DecomposeAffine(offset, linear) ? section() : projective();
    };
    return {
        .unit_to_world = std::bit_cast<rhino_xform>(world_to_parameter ? rest_frame(*world_to_parameter) : grid_frame()),
        .order = {cage.Order(0), cage.Order(1), cage.Order(2)},
        .cv_count = {r, s, t},
        .rational = cage.IsRational(),
        .reserved = {}
    };
}

auto rationality(std::span<const double> points) -> std::expected<bool, values::Rhino_error> {
    const auto weights = points | std::views::drop(coordinates_per_point - 1U) | std::views::stride(coordinates_per_point);
    const auto count = static_cast<int>(points.size() / coordinates_per_point);
    return values::require(ON_IsValidPointList(int{axes.size()}, true, count, int{coordinates_per_point}, points.data()) && !std::ranges::contains(weights, 0.0), values::Rhino_error::invalid)
        .transform([&] { return std::ranges::any_of(weights, std::bind_back(std::not_equal_to{}, 1.0)); });
}

auto with_definition(const rhino_cage_definition& definition, auto rest, auto deformed) {
    const auto& dimensions = definition.dimensions;
    const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
    const auto construct = [&](int capacity, std::span<const double> points, std::span<const double> knots) {
        const auto offsets = knot_offsets(dimensions);
        const auto lattice = [&](bool rational) {
            auto shape = dimensions;
            shape.rational = shape.rational || rational;
            std::vector<double> generated(knots.empty() ? offsets.back() : 0UZ);
            const auto parameters = knots.empty() ? std::span<const double>{generated} : knots;
            return values::each(axes, [&](std::size_t axis) {
                const auto order = std::span{shape.order}[axis];
                const auto count = std::span{shape.cv_count}[axis];
                const auto uniform = [&] {
                    auto* const along = std::span{generated}.subspan(offsets[axis]).data();
                    return ON_MakeClampedUniformKnotVector(order, count, along) && ON_SetKnotVectorDomain(order, count, along, 0.0, 1.0);
                };
                return values::require(knots.empty() ? uniform() : ON_IsValidKnotVector(order, count, knots.subspan(offsets[axis]).data()), values::Rhino_error::invalid);
            }).and_then([&] { return deformed(Lattice{.dimensions = shape, .points = points, .knots = parameters, .offsets = offsets}); });
        };
        return points.empty() ? values::require(knots.empty(), values::Rhino_error::mismatched).and_then(rest)
                              : values::require(std::cmp_equal(points.size(), capacity) && (knots.empty() || knots.size() == offsets.back()), values::Rhino_error::mismatched)
                                    .and_then([&] { return rationality(points); })
                                    .and_then(lattice);
    };
    const auto capacity = values::product_of(dimensions.cv_count, int{coordinates_per_point}).and_then([&](int size) {
        return values::require(std::ranges::min(dimensions.order) >= 2 && std::ranges::equal(dimensions.order, dimensions.cv_count, std::ranges::less_equal{}) && frame.IsValid() && frame.IsAffine(),
            values::Rhino_error::invalid)
            .transform([size] { return size; });
    });
    return values::build_from(construct, capacity, values::elements_of(definition.homogeneous_points, definition.coordinate_count), values::elements_of(definition.knots, definition.knot_count));
}

auto write_lattice(ON_NurbsCage& cage, const Lattice& lattice) -> std::expected<void, values::Rhino_error> {
    const auto& [order0, order1, order2] = lattice.dimensions.order;
    const auto& [r, s, t] = lattice.dimensions.cv_count;
    return values::require(cage.Create(int{axes.size()}, lattice.dimensions.rational, order0, order1, order2, r, s, t), values::Rhino_error::out_of_memory)
        .and_then([&] {
            return transfer_points(cage, lattice.points, [](auto storage, auto source) static { std::ranges::copy(source, storage.begin()); }, [&cage](auto... args) { return cage.SetCV(args...); });
        })
        .transform([&] {
            std::ranges::for_each(std::views::zip(std::span{cage.m_knot}, lattice.offsets, lattice.offsets | std::views::drop(1)), [&](const auto& axis) {
                const auto& [knots, first, last] = axis;
                std::ranges::copy(lattice.knots.subspan(first, last - first), knots);
            });
        });
}

auto read_cage(const ON_NurbsCage& cage, rhino_cage description, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots) -> std::expected<rhino_cage, values::Rhino_error> {
    const auto offsets = knot_offsets(description);
    ON_SimpleArray<double> points;
    ON_SimpleArray<double> parameters;
    return values::product_of(description.cv_count, int{coordinates_per_point})
        .and_then([&](int capacity) {
            return values::require(points.Reserve(static_cast<std::size_t>(capacity)) && parameters.Reserve(offsets.back()), values::Rhino_error::out_of_memory).and_then([&] {
                points.SetCount(capacity);
                return transfer_points(
                    cage,
                    std::views::counted(points.Array(), capacity),
                    [](auto source, auto storage) static { std::ranges::copy(source, storage.begin()); },
                    [&cage](auto... args) { return cage.GetCV(args...); });
            });
        })
        .transform([&] {
            std::ranges::for_each(axes, [&](std::size_t axis) { parameters.Append(static_cast<int>(offsets[axis + 1U] - offsets[axis]), std::span{cage.m_knot}[axis]); });
            coordinates = std::move(points);
            knots = std::move(parameters);
            return description;
        });
}

auto refine(const Lattice& lattice, std::size_t axis, double knot, int multiplicity, ON_SimpleArray<double>& coordinates, ON_SimpleArray<double>& knots)
    -> std::expected<rhino_cage, values::Rhino_error> {
    const auto [first, last] = std::array{lattice.offsets[axis], lattice.offsets[axis + 1U]};
    const auto along = lattice.knots.subspan(first, last - first);
    const auto counts = std::span{lattice.dimensions.cv_count};
    const int order = std::span{lattice.dimensions.order}[axis];
    const int count = counts[axis];
    ON_Interval domain;
    return values::require(
        ON_GetKnotVectorDomain(order, count, along.data(), &domain[0], &domain[1]) && domain.Includes(knot, true) && multiplicity > 0 && multiplicity < order, values::Rhino_error::out_of_range)
        .and_then([&] {
            std::vector<double> scratch(along.size() + static_cast<std::size_t>(multiplicity));
            const auto insert = [&](double* _Nullable row, int stride) {
                std::ranges::copy(along, scratch.begin());
                return ON_InsertKnot(knot, multiplicity, stride, order, count, stride, row, scratch.data(), nullptr);
            };
            const int needed = insert(nullptr, 0);
            const auto added = static_cast<std::size_t>(needed);
            const auto publish = [&](ON_SimpleArray<double> points, ON_SimpleArray<double> parameters) {
                return rationality(points).transform([&](bool rational) {
                    auto dimensions = lattice.dimensions;
                    std::span{dimensions.cv_count}[axis] += needed;
                    dimensions.rational = dimensions.rational || rational;
                    coordinates = std::move(points);
                    knots = std::move(parameters);
                    return dimensions;
                });
            };
            const auto refine_points = [&] {
                const int stride = std::ranges::fold_left(counts.subspan(axis + 1U), int{coordinates_per_point}, std::multiplies{});
                const auto width = static_cast<std::size_t>(stride) * static_cast<std::size_t>(count);
                const auto expanded = width + static_cast<std::size_t>(stride) * added;
                const auto blocks = lattice.points.size() / width;
                const auto extra = static_cast<std::size_t>(stride) * (static_cast<std::size_t>(multiplicity) - added);
                const auto workspace = (static_cast<std::size_t>(order) + added) * static_cast<std::size_t>(stride) + 2UZ * static_cast<std::size_t>(order - 1) + added;
                return values::bounded_count<int>(std::max(workspace, blocks * expanded + extra)).and_then([&](int capacity) {
                    ON_SimpleArray<double> staged;
                    return values::require(staged.Reserve(static_cast<std::size_t>(capacity)), values::Rhino_error::out_of_memory)
                        .and_then([&] {
                            const auto storage = std::views::counted(staged.Array(), capacity);
                            return values::each(std::views::indices(blocks), [&](std::size_t block) {
                                const auto row = storage.subspan(block * expanded, width + static_cast<std::size_t>(stride) * static_cast<std::size_t>(multiplicity));
                                std::ranges::copy(lattice.points.subspan(block * width, width), row.begin());
                                return values::require(insert(row.data(), stride) == needed, values::Rhino_error::declined);
                            });
                        })
                        .transform([&] {
                            staged.SetCount(static_cast<int>(blocks * expanded));
                            return std::move(staged);
                        });
                });
            };
            return values::require(needed > 0 || std::cmp_greater_equal(std::ranges::equal_range(along, knot).size(), multiplicity), values::Rhino_error::declined)
                .and_then(
                    [&] { return values::simple_array_of(std::views::concat(lattice.knots.first(first), std::span<const double>{scratch}.first(along.size() + added), lattice.knots.subspan(last))); })
                .and_then([&](ON_SimpleArray<double> parameters) {
                    return (needed == 0 ? values::simple_array_of(lattice.points) : refine_points()).and_then([&](ON_SimpleArray<double> points) {
                        return publish(std::move(points), std::move(parameters));
                    });
                });
        });
}

// --- [LOCALIZERS]

auto write_localizers(const std::ranges::sized_range auto& rows) -> std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error> {
    const auto write = [&] {
        ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        return values::bounded_count<int>(std::ranges::size(rows))
            .and_then([&](int count) { return values::require(archive.WriteInt(count), values::Rhino_error::failed); })
            .and_then([&] { return values::each(rows, [&](const ON_Localizer& row) { return values::require(row.Write(archive), values::Rhino_error::failed); }); })
            .and_then([&] { return values::elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
            .and_then([](std::span<const std::uint8_t> bytes) static { return values::simple_array_of(bytes); });
    };
    return std::ranges::empty(rows) ? ON_SimpleArray<std::uint8_t>{} : write();
}

auto decode_localizer(const ON_Localizer& localizer) -> std::optional<rhino_localizer> {
    const double outer = localizer.m_d[0];
    const double support = localizer.m_d[1];
    const double falloff = outer - support;
    const auto shaped = [&](rhino_localizer_kind kind, rhino_localizer_shape shape) -> std::optional<rhino_localizer> {
        return rhino_localizer{.kind = kind, .reserved = 0U, .support_distance = support, .falloff_distance = falloff, .shape = shape};
    };
    const auto decode = [&] -> std::optional<rhino_localizer> {
        const auto& point = localizer.m_P;
        const auto& direction = localizer.m_V;
        const auto oriented = [&] { return direction.IsValid() && !direction.IsTiny(); };
        switch (localizer.m_type) {
        case ON_Localizer::sphere_type:
            return point.IsValid() ? shaped(rhino_localizer_kind_sphere, {.center = std::bit_cast<rhino_point>(point)}) : std::nullopt;
        case ON_Localizer::cylinder_type: {
            const ON_Line axis{point, point + direction};
            return oriented() && axis.IsValid() ? shaped(rhino_localizer_kind_cylinder, {.axis = {.from = std::bit_cast<rhino_point>(axis.from), .to = std::bit_cast<rhino_point>(axis.to)}})
                                                : std::nullopt;
        }
        case ON_Localizer::plane_type: {
            ON_Plane plane;
            return ON_IsValid(point.x) && oriented() && plane.CreateFromEquation(ON_PlaneEquation{direction.x, direction.y, direction.z, point.x}) && plane.IsValid()
                       ? shaped(rhino_localizer_kind_plane, {.plane = values::plane_record(plane)})
                       : std::nullopt;
        }
        case ON_Localizer::no_type:
        case ON_Localizer::curve_type:
        case ON_Localizer::surface_type:
        case ON_Localizer::distance_type:
        case ON_Localizer::force_32bit_localizer_type:
            return std::nullopt;
        }
    };
    return ON_IsValid(outer) && ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) ? decode() : std::nullopt;
}

auto inherited_localizers(ON_MorphControl& control, const rhino_archive& source) -> std::expected<void, values::Rhino_error> {
    const auto read = [&](std::span<const std::uint8_t> bytes) {
        ON_Read3dmBufferArchive archive{bytes.size(), bytes.data(), false, source.version, source.opennurbs};
        int count{};
        return values::require(archive.ReadInt(&count) && count >= 0 && std::cmp_less_equal(count, bytes.size()) && (count == 0 || control.m_localizers.Reserve(static_cast<std::size_t>(count))),
            values::Rhino_error::invalid)
            .and_then([&] { return values::each(std::views::indices(count), [&](int) { return values::require(control.m_localizers.AppendNew().Read(archive), values::Rhino_error::invalid); }); })
            .and_then([&] { return values::require(archive.AtEnd(), values::Rhino_error::invalid); });
    };
    return source.count == 0U ? std::expected<void, values::Rhino_error>{}
                              : values::require(source.version > 0, values::Rhino_error::invalid).and_then([&] { return values::elements_of(source.data, source.count); }).and_then(read);
}

auto add_localizer(ON_MorphControl& control, const rhino_localizer& localizer) -> std::expected<void, values::Rhino_error> {
    const auto& [kind, _, support, falloff, shape] = localizer;
    const auto add = [&] {
        return values::visit_enumerator(kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_localizer_kind_control>) -> std::expected<bool, values::Rhino_error> { return control.AddControlLocalizer(support, falloff); },
                [&](magic_enum::enum_constant<rhino_localizer_kind_sphere>) -> std::expected<bool, values::Rhino_error> {
                    return values::point_of(shape.center).transform([&](ON_3dPoint point) { return control.AddSphereLocalizer(point, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_cylinder>) -> std::expected<bool, values::Rhino_error> {
                    return values::line_of(shape.axis).transform([&](ON_Line axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_box>) -> std::expected<bool, values::Rhino_error> {
                    return values::check(std::bit_cast<ON_BoundingBox>(shape.box)).transform([&](ON_BoundingBox box) { return control.AddBoxLocalizer(box, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_plane>) -> std::expected<bool, values::Rhino_error> {
                    return values::plane_of(shape.plane).transform([&](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
                },
                [&](magic_enum::enum_constant<rhino_localizer_kind_convex>) -> std::expected<bool, values::Rhino_error> {
                    return values::elements_of(shape.convex.planes, shape.convex.count)
                        .and_then([](std::span<const rhino_plane> planes) { return values::traverse(planes, values::plane_of); })
                        .and_then([](const std::vector<ON_Plane>& planes) { return values::simple_array_of(planes); })
                        .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
                }
            });
    };
    return values::require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), values::Rhino_error::invalid)
        .and_then(add)
        .and_then([](bool accepted) static { return values::require(accepted, values::Rhino_error::invalid); });
}

// --- [CAGES]

auto with_volume(const ON_Geometry& geometry, auto read) {
    const auto control = values::borrowed(ON_MorphControl::Cast(&geometry));
    return control ? values::require(std::cmp_equal(control->m_varient, std::to_underlying(rhino_control_kind_cage)), values::Rhino_error::mismatched).and_then([&] {
        return read(control->m_nurbs_cage, values::borrowed(&control->m_nurbs_cage0), control->m_localizers);
    })
                   : values::as<ON_NurbsCage>(geometry).and_then([&](const ON_NurbsCage& cage) { return read(cage, std::nullopt, {}); });
}

auto read_localizers(const ON_Geometry& geometry, std::optional<ON_SimpleArray<std::uint8_t>&> retained) -> std::expected<std::vector<rhino_localizer>, values::Rhino_error> {
    const auto collect = [&](std::span<const ON_Localizer> rows) {
        std::vector<rhino_localizer> decoded;
        std::vector<std::reference_wrapper<const ON_Localizer>> opaque;
        std::ranges::for_each(rows, [&](const ON_Localizer& entry) {
            const auto parsed = decode_localizer(entry);
            decoded.append_range(parsed);
            opaque.append_range(!parsed && retained ? std::optional{std::cref(entry)} : std::nullopt);
        });
        return values::each(retained, [&](ON_SimpleArray<std::uint8_t>& out) {
            return write_localizers(opaque).transform([&out](ON_SimpleArray<std::uint8_t> bytes) { out = std::move(bytes); });
        }).transform([&] { return std::move(decoded); });
    };
    const auto control = values::borrowed(ON_MorphControl::Cast(&geometry));
    return control ? collect(control->m_localizers) : values::as<ON_NurbsCage>(geometry).and_then([&](const ON_NurbsCage&) { return collect({}); });
}

auto read_volume(const ON_Geometry& geometry, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots, std::optional<ON_SimpleArray<std::uint8_t>&> localizers)
    -> std::expected<rhino_cage, values::Rhino_error> {
    return with_volume(geometry, [&](const ON_NurbsCage& cage, std::optional<const ON_Xform&> transform, std::span<const ON_Localizer> rows) {
        return values::require(std::cmp_equal(cage.Dimension(), axes.size()) && cage.IsValid(), values::Rhino_error::invalid)
            .and_then([&] { return values::decode_optional(localizers, [&](ON_SimpleArray<std::uint8_t>&) { return write_localizers(rows); }); })
            .and_then([&](std::optional<ON_SimpleArray<std::uint8_t>> bytes) {
                return read_cage(cage, description_of(cage, transform), points, knots).transform([&](rhino_cage description) {
                    std::ranges::for_each(bytes, [&](ON_SimpleArray<std::uint8_t>& data) { *localizers = std::move(data); });
                    return description;
                });
            });
    });
}

auto build_rest(ON_NurbsCage& cage, const rhino_cage& dimensions) -> std::expected<void, values::Rhino_error> {
    const auto& [order0, order1, order2] = dimensions.order;
    const auto& [count0, count1, count2] = dimensions.cv_count;
    const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
    const ON_BoundingBox unit{ON_3dPoint::Origin, ON_3dPoint{1.0, 1.0, 1.0}};
    return values::require(cage.Create(unit, order0, order1, order2, count0, count1, count2) && (!dimensions.rational || cage.MakeRational()), values::Rhino_error::out_of_memory).and_then([&] {
        return values::require(cage.Transform(frame) && cage.IsValid(), values::Rhino_error::invalid);
    });
}

auto build_cage(ON_NurbsCage& cage, const rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    return with_definition(
        definition,
        [&] { return build_rest(cage, definition.dimensions); },
        [&](const Lattice& lattice) { return write_lattice(cage, lattice).and_then([&] { return values::require(cage.IsValid(), values::Rhino_error::invalid); }); });
}

}

extern "C" rhino_status rhino_cage_create(const rhino_cage_definition* definition, void* _Nullable* _Nonnull cage) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [](const rhino_cage_definition& data) static {
            auto lattice = std::make_unique<ON_NurbsCage>();
            return build_cage(*lattice, data).transform([&] { return std::move(lattice); });
        },
        values::borrowed(definition));
}

extern "C" void rhino_cage_destroy(void* _Nullable cage) noexcept { std::default_delete<ON_NurbsCage>{}(static_cast<ON_NurbsCage*>(cage)); }

extern "C" rhino_status rhino_cage_read(const void* geometry, rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [=](ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            const auto archive = values::borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(localizers));
            return values::as<ON_Geometry>(geometry).and_then([&](const ON_Geometry& lent) { return read_volume(lent, points, parameters, archive); });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rhino_status rhino_cage_localizers_read(const void* geometry, rhino_rows localizers, void* _Nullable retained) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            const auto archive = values::borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(retained));
            return values::as<ON_Geometry>(geometry)
                .and_then([&](const ON_Geometry& lent) { return read_localizers(lent, archive); })
                .transform([&receiver](const std::vector<rhino_localizer>& decoded) { values::deliver(receiver, decoded); });
        },
        values::receiver_of(localizers));
}

extern "C" rhino_status rhino_cage_refine(
    const rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rhino_cage* cage, void* homogeneous_points, void* knots) noexcept {
    return values::boundary(
        values::borrowed(cage),
        [knot, direction, multiplicity](const rhino_cage_definition& data, ON_SimpleArray<double>& points, ON_SimpleArray<double>& parameters) {
            const auto insert = [&](const Lattice& lattice) { return refine(lattice, static_cast<std::size_t>(direction), knot, multiplicity, points, parameters); };
            const auto rest = [&] {
                ON_NurbsCage made;
                ON_SimpleArray<double> rest_points;
                ON_SimpleArray<double> rest_knots;
                return build_rest(made, data.dimensions).and_then([&] { return read_cage(made, data.dimensions, rest_points, rest_knots); }).and_then([&](const rhino_cage& dimensions) {
                    return insert(Lattice{.dimensions = dimensions, .points = rest_points, .knots = rest_knots, .offsets = knot_offsets(dimensions)});
                });
            };
            return values::require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(knot), values::Rhino_error::out_of_range).and_then([&] {
                return with_definition(data, rest, insert);
            });
        },
        values::borrowed(definition),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        values::borrowed(static_cast<ON_SimpleArray<double>*>(knots)));
}

extern "C" rhino_status rhino_cage_section_create(const rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface) noexcept {
    return values::boundary(
        values::borrowed(surface),
        [=](const rhino_cage_definition& data) {
            ON_NurbsCage cage;
            return values::require(direction >= 0 && std::cmp_less(direction, axes.size()) && ON_IsValid(parameter), values::Rhino_error::out_of_range)
                .and_then([&] { return build_cage(cage, data); })
                .and_then([&] { return values::require(cage.Domain(direction).Includes(parameter), values::Rhino_error::out_of_range); })
                .and_then([&] { return values::adopt(std::unique_ptr<ON_Geometry>{cage.IsoSurface(direction, parameter)}); });
        },
        values::borrowed(definition));
}

// --- [CONTROLS]

namespace {

auto rest_transform(const ON_NurbsCage& cage, const rhino_cage& definition) -> std::expected<ON_Xform, values::Rhino_error> {
    const auto frame = std::bit_cast<ON_Xform>(definition.unit_to_world);
    const auto origin = frame * ON_3dPoint::Origin;
    const std::array dimensions{frame * ON_3dVector::XAxis, frame * ON_3dVector::YAxis, frame * ON_3dVector::ZAxis};
    const std::array domains{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    auto active = axes | std::views::filter([&dimensions](std::size_t axis) { return !dimensions[axis].IsZero(); });
    const auto rank = static_cast<int>(std::ranges::distance(active));
    const auto complete = [&] {
        const auto first = active.front();
        const auto along_line = [&] {
            const ON_Plane perpendicular{ON_3dPoint::Origin, dimensions[first]};
            auto basis = dimensions;
            basis[(first + 1U) % axes.size()] = perpendicular.xaxis;
            basis[(first + 2U) % axes.size()] = perpendicular.yaxis;
            return basis;
        };
        const auto in_plane = [&] {
            auto basis = dimensions;
            const auto missing = std::ranges::find_if(dimensions, [](const ON_3dVector& axis) static { return axis.IsZero(); });
            basis[static_cast<std::size_t>(missing - dimensions.begin())] = ON_CrossProduct(dimensions[first], dimensions[active.back()]);
            return basis;
        };
        return std::cmp_equal(rank, axes.size()) ? dimensions : rank == 1 ? along_line() : in_plane();
    };
    return values::require(rank > 0 && frame.Rank() == 1 + rank, values::Rhino_error::invalid).and_then([&] {
        const auto [r, s, t] = complete();
        ON_Xform basis{origin, r, s, t};
        const auto span = [&](std::size_t axis) { return dimensions[axis].IsZero() ? 0.0 : domains[axis].Length(); };
        const auto scale = ON_Xform::DiagonalTransformation(span(0), span(1), span(2));
        const auto shift = ON_Xform::TranslationTransformation(domains[0].Min(), domains[1].Min(), domains[2].Min());
        return values::require(basis.Invert(), values::Rhino_error::invalid).and_then([&] { return values::check(shift * scale * basis); });
    });
}

auto visit_control(auto& control, rhino_control_kind kind, auto visit) {
    return values::visit_enumerator(kind,
        values::Overloaded{
            [](magic_enum::enum_constant<rhino_control_kind_unset>) static -> decltype(visit(control.m_nurbs_curve0, control.m_nurbs_curve, control.m_nurbs_curve_domain)) {
                return std::unexpected{values::Rhino_error::invalid};
            },
            [&](magic_enum::enum_constant<rhino_control_kind_curves>) { return visit(control.m_nurbs_curve0, control.m_nurbs_curve, control.m_nurbs_curve_domain); },
            [&](magic_enum::enum_constant<rhino_control_kind_surfaces>) { return visit(control.m_nurbs_surface0, control.m_nurbs_surface, std::span{control.m_nurbs_surface_domain}); },
            [&](magic_enum::enum_constant<rhino_control_kind_cage>) { return visit(control.m_nurbs_cage0, control.m_nurbs_cage); }
        });
}

auto shape_control(ON_MorphControl& control, const rhino_control_definition& definition, std::optional<const rhino_control_state&> state) -> std::expected<void, values::Rhino_error> {
    const auto& geometry = definition.geometry;
    const auto paired = [&]<typename Geometry>(auto& origin, auto& target, auto domains) {
        return values::build_from(
            [&](const Geometry& from, const Geometry& to) { return values::require(from.GetNurbForm(origin) != 0 && to.GetNurbForm(target) != 0, values::Rhino_error::invalid).transform(domains); },
            values::as<Geometry>(geometry.pair.origin),
            values::as<Geometry>(geometry.pair.target));
    };
    control.m_varient = static_cast<int>(definition.kind);
    return visit_control(control,
        definition.kind,
        values::Overloaded{
            [&](ON_Xform& origin, ON_NurbsCage& target) {
                return build_cage(target, geometry.cage)
                    .and_then([&] { return state ? values::check(std::bit_cast<ON_Xform>(state->reference.world_to_parameter)) : rest_transform(target, geometry.cage.dimensions); })
                    .transform([&](const ON_Xform& map) { origin = map; });
            },
            [&](ON_NurbsCurve& origin, ON_NurbsCurve& target, ON_Interval& domain) {
                return paired.template operator()<ON_Curve>(origin, target, [&] { domain = state ? std::bit_cast<ON_Interval>(state->reference.curve_domain) : origin.Domain(); });
            },
            [&](ON_NurbsSurface& origin, ON_NurbsSurface& target, std::span<ON_Interval, 2> domains) {
                return paired.template operator()<ON_Surface>(origin, target, [&] {
                    std::ranges::transform(std::views::indices(std::ssize(domains)), std::ranges::begin(domains), [&](auto slot) {
                        return state ? std::bit_cast<ON_Interval>(std::span{state->reference.surface_domains}[static_cast<std::size_t>(slot)]) : origin.Domain(static_cast<int>(slot));
                    });
                });
            }
        });
}

auto create_control(
    const rhino_control_definition& definition, std::optional<const rhino_control_state&> state, std::optional<const rhino_archive&> retained, std::span<const rhino_localizer> localizers)
    -> std::expected<std::unique_ptr<ON_MorphControl>, values::Rhino_error> {
    auto made = std::make_unique<ON_MorphControl>();
    const auto legacy = [&] {
        const auto load = [&] {
            const auto& cage = definition.geometry.cage;
            return inherited_localizers(*made, rhino_archive{.data = cage.localizers, .count = cage.localizer_size, .version = ON_BinaryArchive::CurrentArchiveVersion(), .opennurbs = ON::Version()});
        };
        return definition.kind == rhino_control_kind_cage ? load() : std::expected<void, values::Rhino_error>{};
    };
    return values::each(state,
        [&](const rhino_control_state& held) {
            return values::require(held.kind == definition.kind, values::Rhino_error::mismatched).and_then([&] {
                return values::valid(held.settings.tolerance).transform([&](double tolerance) {
                    made->m_sporh_tolerance = tolerance;
                    made->m_sporh_bQuickPreview = held.settings.quick_preview;
                    made->m_sporh_bPreserveStructure = held.settings.preserve_structure;
                });
            });
        })
        .and_then([&] { return shape_control(*made, definition, state); })
        .and_then([&] { return values::require(made->IsValid(), values::Rhino_error::invalid); })
        .and_then([&] { return retained ? inherited_localizers(*made, *retained) : legacy(); })
        .and_then([&] { return values::each(localizers, [&](const rhino_localizer& row) { return add_localizer(*made, row); }); })
        .transform([&] { return std::move(made); });
}

auto read_control(const ON_MorphControl& control, std::optional<ON_SimpleArray<ON_Geometry*>&> guides, std::optional<ON_SimpleArray<std::uint8_t>&> retained)
    -> std::expected<rhino_control_state, values::Rhino_error> {
    const auto kind = static_cast<rhino_control_kind>(control.m_varient);
    std::vector<std::unique_ptr<ON_Geometry>> copies;
    const auto pair = [&]<typename Geometry>(const Geometry& origin, const Geometry& target, rhino_control_reference reference) -> std::expected<rhino_control_reference, values::Rhino_error> {
        std::ranges::for_each(guides, [&](const ON_SimpleArray<ON_Geometry*>&) {
            copies.emplace_back(std::make_unique<Geometry>(origin));
            copies.emplace_back(std::make_unique<Geometry>(target));
        });
        return reference;
    };
    return visit_control(control,
        kind,
        values::Overloaded{
            [&](const ON_NurbsCurve& origin, const ON_NurbsCurve& target, const ON_Interval& domain) {
                return pair(origin, target, rhino_control_reference{.curve_domain = std::bit_cast<rhino_interval>(domain)});
            },
            [&](const ON_NurbsSurface& origin, const ON_NurbsSurface& target, std::span<const ON_Interval, 2> domains) {
                return pair(origin, target, rhino_control_reference{.surface_domains = {std::bit_cast<rhino_interval>(domains[0]), std::bit_cast<rhino_interval>(domains[1])}});
            },
            [](const ON_Xform& map, const ON_NurbsCage&) static -> std::expected<rhino_control_reference, values::Rhino_error> {
                return rhino_control_reference{.world_to_parameter = std::bit_cast<rhino_xform>(map)};
            }
        })
        .and_then([&](rhino_control_reference reference) {
            return values::decode_optional(guides, [&](const ON_SimpleArray<ON_Geometry*>&) {
                return values::simple_array_of(copies, &std::unique_ptr<ON_Geometry>::get);
            }).and_then([&](std::optional<ON_SimpleArray<ON_Geometry*>> geometry) {
                return values::each(retained, [&](ON_SimpleArray<std::uint8_t>& out) {
                    return write_localizers(control.m_localizers).transform([&out](ON_SimpleArray<std::uint8_t> bytes) { out = std::move(bytes); });
                }).transform([&] {
                    std::ranges::for_each(geometry, [&](ON_SimpleArray<ON_Geometry*>& staged) {
                        *guides = std::move(staged);
                        std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release);
                    });
                    return rhino_control_state{
                        .kind = kind,
                        .archive_version = ON_BinaryArchive::CurrentArchiveVersion(),
                        .archive_opennurbs = ON::Version(),
                        .reserved = 0U,
                        .settings = {.tolerance = control.m_sporh_tolerance, .preserve_structure = control.m_sporh_bPreserveStructure, .quick_preview = control.m_sporh_bQuickPreview, .reserved = {}},
                        .reference = reference
                    };
                });
            });
        });
}

}

extern "C" rhino_status rhino_morph_control_create(const rhino_control_definition* definition, const rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return rhino_morph_control_create_with_state(definition, nullptr, nullptr, localizers, count, control);
}

extern "C" rhino_status rhino_morph_control_create_with_state(const rhino_control_definition* definition,
    const rhino_control_state* _Nullable state,
    const rhino_archive* _Nullable retained,
    const rhino_localizer* _Nullable localizers,
    size_t count,
    void* _Nullable* _Nonnull control) noexcept {
    return values::boundary(
        values::borrowed(control),
        [=](const rhino_control_definition& data) {
            return values::elements_of(localizers, count).and_then([&](std::span<const rhino_localizer> rows) {
                return create_control(data, values::borrowed(state), values::borrowed(retained), rows);
            });
        },
        values::borrowed(definition));
}

extern "C" rhino_status rhino_morph_control_read(const void* control, rhino_control_state* state, void* _Nullable guides, void* _Nullable retained) noexcept {
    return values::boundary(values::borrowed(state), [=] {
        return values::as<ON_MorphControl>(control).and_then([&](const ON_MorphControl& source) {
            return read_control(source, values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(guides)), values::borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(retained)));
        });
    });
}

}
