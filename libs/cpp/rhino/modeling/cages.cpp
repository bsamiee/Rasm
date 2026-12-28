#include "cages.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "morphs.h"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto axes = std::views::indices(std::extent_v<decltype(rhino_cage::cv_count)>);
constexpr std::size_t coordinates_per_point = sizeof(ON_4dPoint) / sizeof(double);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LATTICES]

auto knot_offsets(const rhino_cage& cage) -> std::array<std::size_t, axes.size() + 1U> {
    const auto counts = std::views::zip_transform([](int order, int count) static { return static_cast<std::size_t>(ON_KnotCount(order, count)); }, cage.order, cage.cv_count);
    std::array<std::size_t, axes.size() + 1U> offsets{};
    std::inclusive_scan(counts.begin(), counts.end(), std::span{offsets}.last(axes.size()).begin());
    return offsets;
}

auto each_control(const rhino_cage& cage, auto coordinates, auto visit) -> std::expected<void, values::Rhino_error> {
    const auto& [r, s, _] = cage.cv_count;
    return each(std::views::indices(static_cast<int>(coordinates.size() / coordinates_per_point)), [&](int index) {
        const auto point = coordinates.subspan(static_cast<std::size_t>(index) * coordinates_per_point, coordinates_per_point);
        return values::require(visit(index % r, index / r % s, index / r / s, ON::homogeneous_rational, point.data()), values::Rhino_error::failed);
    });
}

auto write_cage(ON_NurbsCage& target, const rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    const auto& cage = definition.cage;
    const auto capacity = values::product_of(cage.cv_count, int{coordinates_per_point}).and_then([&cage](int size) {
        return values::require(std::ranges::min(cage.order) >= 2 && std::ranges::equal(cage.order, cage.cv_count, std::ranges::less_equal{}), values::Rhino_error::invalid).transform([size] {
            return size;
        });
    });
    return values::build_from(
        [&](int size, std::span<const double> points, std::span<const double> knots) {
            const auto offsets = knot_offsets(cage);
            const auto weights = points | std::views::drop(coordinates_per_point - 1U) | std::views::stride(coordinates_per_point);
            const auto& [order0, order1, order2] = cage.order;
            const auto& [r, s, t] = cage.cv_count;
            return values::require(std::cmp_equal(points.size(), size) && knots.size() == offsets.back(), values::Rhino_error::mismatched)
                .and_then([&] {
                    const bool rational = std::ranges::any_of(weights, std::bind_back(std::not_equal_to{}, 1.0));
                    return values::require(target.Create(int{axes.size()}, rational, order0, order1, order2, r, s, t), values::Rhino_error::out_of_memory);
                })
                .and_then([&] { return each_control(cage, points, [&target](auto... at) { return target.SetCV(at...); }); })
                .and_then([&] {
                    std::ranges::for_each(std::views::zip(std::span{target.m_knot}, offsets, offsets | std::views::drop(1)), [&knots](const auto& axis) {
                        const auto& [along, first, last] = axis;
                        std::ranges::copy(knots.subspan(first, last - first), along);
                    });
                    return values::require(target.IsValid(), values::Rhino_error::invalid);
                });
        },
        capacity,
        values::elements_of(definition.homogeneous_points, definition.coordinate_count),
        values::elements_of(definition.knots, definition.knot_count));
}

auto frame_of(const ON_NurbsCage& cage) -> std::expected<ON_Xform, values::Rhino_error> {
    const auto corner = [&cage](int r, int s, int t) {
        ON_3dPoint point;
        return cage.GetCV(r, s, t, point) ? point : ON_3dPoint::NanPoint;
    };
    const auto& [r, s, t] = cage.m_cv_count;
    const auto origin = corner(0, 0, 0);
    const auto [along_r, along_s, along_t] = std::array{cage.Domain(0), cage.Domain(1), cage.Domain(2)};
    ON_Xform world_to_unit{origin, corner(r - 1, 0, 0) - origin, corner(0, s - 1, 0) - origin, corner(0, 0, t - 1) - origin};
    return values::require(world_to_unit.Invert(), values::Rhino_error::invalid).transform([&] {
        return ON_Xform::TranslationTransformation(along_r.Min(), along_s.Min(), along_t.Min()) * ON_Xform::DiagonalTransformation(along_r.Length(), along_s.Length(), along_t.Length())
               * world_to_unit;
    });
}

auto read_cage(const ON_NurbsCage& cage, const ON_Xform& world_to_parameter, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots) -> std::expected<rhino_cage, values::Rhino_error> {
    const auto& [r, s, t] = cage.m_cv_count;
    const rhino_cage description{.world_to_parameter = std::bit_cast<rhino_xform>(world_to_parameter), .order = {cage.Order(0), cage.Order(1), cage.Order(2)}, .cv_count = {r, s, t}};
    return values::require(std::cmp_equal(cage.Dimension(), axes.size()) && cage.IsValid(), values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(description.cv_count, int{coordinates_per_point}); })
        .and_then([&](int capacity) {
            return values::require(points.Reserve(static_cast<std::size_t>(capacity)) && knots.Reserve(knot_offsets(description).back()), values::Rhino_error::out_of_memory).and_then([&] {
                points.SetCount(capacity);
                return each_control(description, std::views::counted(points.Array(), capacity), [&cage](auto... at) { return cage.GetCV(at...); });
            });
        })
        .transform([&] {
            std::ranges::for_each(axes, [&](std::size_t axis) { knots.Append(cage.KnotCount(static_cast<int>(axis)), std::span{cage.m_knot}[axis]); });
            return description;
        });
}

// --- [LOCALIZERS]

auto archived_localizers(std::span<const std::reference_wrapper<const ON_Localizer>> rows) -> std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error> {
    const auto write = [rows] {
        ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        return values::bounded_count<int>(rows.size())
            .and_then([&](int count) { return values::require(archive.WriteInt(count), values::Rhino_error::failed); })
            .and_then([&] { return each(rows, [&](const ON_Localizer& row) { return values::require(row.Write(archive), values::Rhino_error::failed); }); })
            .and_then([&] { return values::elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
            .and_then([](std::span<const std::uint8_t> bytes) static { return values::simple_array_of(bytes); });
    };
    return rows.empty() ? ON_SimpleArray<std::uint8_t>{} : write();
}

auto restore_localizers(ON_MorphControl& control, std::span<const std::uint8_t> bytes) -> std::expected<void, values::Rhino_error> {
    const auto read = [&] {
        ON_Read3dmBufferArchive archive{bytes.size(), bytes.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        int count{};
        return values::require(archive.ReadInt(&count) && count >= 0 && std::cmp_less_equal(count, bytes.size()) && (count == 0 || control.m_localizers.Reserve(static_cast<std::size_t>(count))),
            values::Rhino_error::invalid)
            .and_then([&] { return each(std::views::indices(count), [&](int) { return values::require(control.m_localizers.AppendNew().Read(archive), values::Rhino_error::invalid); }); });
    };
    return bytes.empty() ? std::expected<void, values::Rhino_error>{} : read();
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
            return oriented() && axis.IsValid() ? shaped(rhino_localizer_kind_cylinder, {.axis = std::bit_cast<rhino_line>(axis)}) : std::nullopt;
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

auto add_localizer(ON_MorphControl& control, const rhino_localizer& localizer) -> std::expected<void, values::Rhino_error> {
    const auto& [kind, _, support, falloff, shape] = localizer;
    const auto add = [&] {
        return values::visit_enumerator(kind,
            Overloaded{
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
                        .and_then([](std::span<const rhino_plane> planes) static { return traverse(planes, values::plane_of); })
                        .and_then([](const std::vector<ON_Plane>& planes) static { return values::simple_array_of(planes); })
                        .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
                }
            });
    };
    return values::require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), values::Rhino_error::invalid)
        .and_then(add)
        .and_then([](bool accepted) static { return values::require(accepted, values::Rhino_error::invalid); });
}

// --- [CONTROLS]

template <std::derived_from<ON_Geometry> Geometry>
auto pair_guides(const rhino_control_pair& pair, auto& origin, auto& target, std::span<ON_Interval> domains, auto whole) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const Geometry& from, const Geometry& to, std::span<const rhino_interval> given) {
            const auto stated = given | std::views::transform([](const rhino_interval& domain) static { return std::bit_cast<ON_Interval>(domain); });
            return values::require(given.empty() || given.size() == domains.size(), values::Rhino_error::mismatched)
                .and_then([&] {
                    return values::require(std::ranges::all_of(stated, [](const ON_Interval& domain) static { return domain.IsValid() && domain.IsIncreasing(); }) && from.GetNurbForm(origin) != 0
                                               && to.GetNurbForm(target) != 0,
                        values::Rhino_error::invalid);
                })
                .transform([&] {
                    std::ranges::copy(whole(origin), domains.begin());
                    std::ranges::copy(stated, domains.begin());
                });
        },
        values::as<Geometry>(pair.origin),
        values::as<Geometry>(pair.target),
        values::elements_of(pair.domains, pair.domain_count));
}

auto shape_control(ON_MorphControl& control, const rhino_control_definition& definition) -> std::expected<void, values::Rhino_error> {
    control.m_varient = static_cast<int>(definition.kind);
    control.m_sporh_bQuickPreview = definition.settings.quick_preview;
    control.m_sporh_bPreserveStructure = definition.settings.preserve_structure;
    return values::visit_enumerator(definition.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_control_kind_curves>) {
                return pair_guides<ON_Curve>(
                    definition.shape.pair, control.m_nurbs_curve0, control.m_nurbs_curve, std::views::counted(&control.m_nurbs_curve_domain, 1), [](const ON_NurbsCurve& origin) static {
                        return std::array{origin.Domain()};
                    });
            },
            [&](magic_enum::enum_constant<rhino_control_kind_surfaces>) {
                return pair_guides<ON_Surface>(definition.shape.pair, control.m_nurbs_surface0, control.m_nurbs_surface, control.m_nurbs_surface_domain, [](const ON_NurbsSurface& origin) static {
                    return std::array{origin.Domain(0), origin.Domain(1)};
                });
            },
            [&](magic_enum::enum_constant<rhino_control_kind_cage>) {
                const auto& cage = definition.shape.cage;
                return values::check(std::bit_cast<ON_Xform>(cage.cage.world_to_parameter)).and_then([&](const ON_Xform& world_to_parameter) {
                    control.m_nurbs_cage0 = world_to_parameter;
                    return write_cage(control.m_nurbs_cage, cage);
                });
            }
        });
}

auto create_control(const rhino_control_definition& definition) -> std::expected<std::unique_ptr<ON_MorphControl>, values::Rhino_error> {
    auto made = std::make_unique<ON_MorphControl>();
    return values::build_from(
        [&](double tolerance, std::span<const rhino_localizer> localizers, std::span<const std::uint8_t> opaque) {
            made->m_sporh_tolerance = tolerance;
            return shape_control(*made, definition)
                .and_then([&] { return values::require(made->IsValid(), values::Rhino_error::invalid); })
                .and_then([&] { return restore_localizers(*made, opaque); })
                .and_then([&] { return each(localizers, [&](const rhino_localizer& row) { return add_localizer(*made, row); }); })
                .transform([&] { return std::move(made); });
        },
        values::valid(definition.settings.tolerance),
        values::elements_of(definition.localizers, definition.localizer_count),
        values::elements_of(definition.opaque, definition.opaque_size));
}

auto hand_over(ON_SimpleArray<ON_Geometry*>& guides, std::unique_ptr<ON_Geometry> origin, std::unique_ptr<ON_Geometry> target) -> std::expected<void, values::Rhino_error> {
    return values::require(guides.Reserve(2U) != nullptr, values::Rhino_error::out_of_memory).transform([&] {
        guides.Append(origin.release());
        guides.Append(target.release());
    });
}

auto read_shape(const ON_MorphControl& control, ON_SimpleArray<ON_Geometry*>& guides, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots)
    -> std::expected<rhino_control_state, values::Rhino_error> {
    const auto kind = static_cast<rhino_control_kind>(control.m_varient);
    const auto stated = [&](std::array<ON_Interval, 2> domains, const rhino_cage& cage) {
        return rhino_control_state{
            .kind = kind,
            .reserved = 0U,
            .settings = {.tolerance = control.m_sporh_tolerance, .preserve_structure = control.m_sporh_bPreserveStructure, .quick_preview = control.m_sporh_bQuickPreview, .reserved = {}},
            .domains = {std::bit_cast<rhino_interval>(domains.front()), std::bit_cast<rhino_interval>(domains.back())},
            .cage = cage
        };
    };
    return values::visit_enumerator(kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_control_kind_curves>) {
                return hand_over(guides, std::make_unique<ON_NurbsCurve>(control.m_nurbs_curve0), std::make_unique<ON_NurbsCurve>(control.m_nurbs_curve)).transform([&] {
                    return stated({control.m_nurbs_curve_domain, ON_Interval::EmptyInterval}, {});
                });
            },
            [&](magic_enum::enum_constant<rhino_control_kind_surfaces>) {
                return hand_over(guides, std::make_unique<ON_NurbsSurface>(control.m_nurbs_surface0), std::make_unique<ON_NurbsSurface>(control.m_nurbs_surface)).transform([&] {
                    return stated({control.m_nurbs_surface_domain[0], control.m_nurbs_surface_domain[1]}, {});
                });
            },
            [&](magic_enum::enum_constant<rhino_control_kind_cage>) {
                return read_cage(control.m_nurbs_cage, control.m_nurbs_cage0, points, knots).transform([&](const rhino_cage& cage) {
                    return stated({ON_Interval::EmptyInterval, ON_Interval::EmptyInterval}, cage);
                });
            }
        });
}

auto read_control(const ON_MorphControl& control,
    ON_SimpleArray<ON_Geometry*>& guides,
    ON_SimpleArray<double>& points,
    ON_SimpleArray<double>& knots,
    const rhino_rows& localizers,
    ON_SimpleArray<std::uint8_t>& opaque) -> std::expected<rhino_control_state, values::Rhino_error> {
    std::vector<rhino_localizer> decoded;
    std::vector<std::reference_wrapper<const ON_Localizer>> undecoded;
    std::ranges::for_each(control.m_localizers, [&](const ON_Localizer& row) {
        const auto known = decode_localizer(row);
        decoded.append_range(known);
        undecoded.append_range(known ? std::nullopt : std::optional{std::cref(row)});
    });
    return archived_localizers(undecoded).and_then([&](ON_SimpleArray<std::uint8_t> bytes) {
        return read_shape(control, guides, points, knots).transform([&](const rhino_control_state& state) {
            opaque = std::move(bytes);
            values::deliver(localizers, decoded);
            return state;
        });
    });
}

auto read_lattice(const ON_NurbsCage& cage, ON_SimpleArray<double>& points, ON_SimpleArray<double>& knots, const rhino_rows& localizers) -> std::expected<rhino_control_state, values::Rhino_error> {
    return frame_of(cage).and_then([&](const ON_Xform& world_to_parameter) { return read_cage(cage, world_to_parameter, points, knots); }).transform([&](const rhino_cage& read) {
        values::deliver(localizers, std::span<const rhino_localizer>{});
        return rhino_control_state{.kind = rhino_control_kind_cage, .reserved = 0U, .settings = {}, .domains = {}, .cage = read};
    });
}

}

extern "C" rhino_status rhino_morph_control_create(const rhino_control_definition* definition, void* _Nullable* _Nonnull control) noexcept {
    return values::boundary(borrowed(control), create_control, borrowed(definition));
}

extern "C" rhino_status rhino_morph_control_read(const void* geometry, rhino_control_state* state, void* guides, void* homogeneous_points, void* knots, rhino_rows localizers, void* opaque) noexcept {
    return values::boundary(
        borrowed(state),
        [](const ON_Object& lent,
            ON_SimpleArray<ON_Geometry*>& pair,
            ON_SimpleArray<double>& points,
            ON_SimpleArray<double>& parameters,
            const rhino_rows& rows,
            ON_SimpleArray<std::uint8_t>& bytes) static {
            const auto control = borrowed(ON_MorphControl::Cast(&lent));
            return control ? read_control(*control, pair, points, parameters, rows, bytes)
                           : values::as<ON_NurbsCage>(lent).and_then([&](const ON_NurbsCage& cage) { return read_lattice(cage, points, parameters, rows); });
        },
        borrowed(static_cast<const ON_Object*>(geometry)),
        borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(guides)),
        borrowed(static_cast<ON_SimpleArray<double>*>(homogeneous_points)),
        borrowed(static_cast<ON_SimpleArray<double>*>(knots)),
        values::receiver_of(localizers),
        borrowed(static_cast<ON_SimpleArray<std::uint8_t>*>(opaque)));
}

}
