#include "morphs.h"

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
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct rhino_morph {
    std::vector<std::shared_ptr<const ON_SpaceMorph>> steps;
};

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::modeling {

namespace {

constexpr auto axes = std::views::indices(std::extent_v<decltype(rhino_cage::cv_count)>);
constexpr std::size_t coordinates_per_point = sizeof(ON_4dPoint) / sizeof(double);

struct Lattice {
    rhino_cage cage;
    std::vector<double> points{};
    std::vector<double> knots{};
};

struct Called_morph final : ON_SpaceMorph {
    rhino_morph_function function{};

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return std::bit_cast<ON_3dPoint>(function.place(function.context, std::bit_cast<rhino_point>(point))); }
};

struct Control_morph {
    ON_MorphControl control;
    ON_CageMorph morph;

    explicit Control_morph(const ON_MorphControl& source)
        : control{source}, morph{} {}
};

struct Configured_morph final : ON_SpaceMorph {
    std::span<const std::shared_ptr<const ON_SpaceMorph>> steps;

    Configured_morph(const rhino_morph& morph [[clang::lifetimebound]], rhino_morph_settings settings)
        : steps{morph.steps} {
        SetTolerance(settings.tolerance);
        SetPreserveStructure(settings.preserve_structure);
        SetQuickPreview(settings.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(steps, point, [](ON_3dPoint at, const auto& step) static { return at.IsValid() ? step->MorphPoint(at) : ON_3dPoint::UnsetPoint; });
    }

    auto MorphVector(ON_3dPoint tail, ON_3dVector vector) const -> ON_3dVector override {
        const auto carried = [&] {
            const auto [at, direction] = std::ranges::fold_left(steps.first(steps.size() - 1U), std::pair{tail, vector}, [](const auto& held, const auto& step) static {
                const auto& [origin, offset] = held;
                return origin.IsValid() && offset.IsValid() ? std::pair{step->MorphPoint(origin), step->MorphVector(origin, offset)} : held;
            });
            return at.IsValid() && direction.IsValid() ? steps.back()->MorphVector(at, direction) : ON_3dVector::UnsetVector;
        };
        return steps.empty() ? vector : carried();
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(steps, [&box](const auto& step) { return step->IsIdentity(box); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFINITIONS]

template <std::derived_from<ON_SpaceMorph> Native>
auto configure(std::invocable<Native&> auto initialize) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    auto morph = std::make_shared<Native>();
    return std::invoke(initialize, *morph).transform([&morph] { return std::shared_ptr<const ON_SpaceMorph>{std::move(morph)}; });
}

auto flow(const rhino_morph_flow& args) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto surface = decode_optional(borrowed(args.surface), [](const ON_Geometry& lent) static { return values::as<ON_Surface>(lent); });
    const std::array directions{std::bit_cast<ON_3dVector>(args.origin_up), std::bit_cast<ON_3dVector>(args.target_up)};
    const auto ups = std::ranges::all_of(directions, &ON_3dVector::IsUnset) ? std::nullopt : std::optional{directions};
    return build_from(
        [&](const ON_Curve& from, const ON_Curve& to, std::optional<std::reference_wrapper<const ON_Surface>> on) {
            return configure<CRhinoFlowSpaceMorph>([&](CRhinoFlowSpaceMorph& morph) {
                morph.FlowInit(&from, args.reverse_origin, &to, args.reverse_target, args.prevent_stretching, on ? &on->get() : nullptr);
                const auto radii = std::bit_cast<ON_Interval>(args.radii);
                return require(morph.m_fastflow_crv_from && morph.m_fastflow_crv_to && (!on || morph.m_fastflow_srf_to)
                                   && (!ups || std::ranges::all_of(*ups, [](const ON_3dVector& up) static { return up.IsValid() && !up.IsTiny(); }))
                                   && (radii.IsEmptyInterval() || (radii.IsValid() && radii.IsIncreasing() && ON_IsValidPositiveNumber(radii[0]) && morph.SetRadii(radii[0], radii[1]))),
                    values::Rhino_error::invalid)
                    .transform([&] {
                        morph.m_bStairlike = ups.has_value();
                        std::ranges::for_each(ups, [&](const auto& axes) {
                            morph.m_fastflow_from_up = axes.front().UnitVector();
                            morph.m_fastflow_to_up = axes.back().UnitVector();
                        });
                    });
            });
        },
        values::as<ON_Curve>(args.origin),
        values::as<ON_Curve>(args.target),
        surface);
}

auto step_of(const rhino_morph_definition& definition) -> std::expected<std::shared_ptr<const ON_SpaceMorph>, values::Rhino_error> {
    const auto& source = definition.source;
    return values::visit_enumerator(definition.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_morph_kind_host>) {
                return present(source.host, values::Rhino_error::invalid).transform([](const ON_SpaceMorph& lent) static {
                    return std::shared_ptr<const ON_SpaceMorph>{std::shared_ptr<void>{}, &lent};
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_function>) {
                return configure<Called_morph>([&](Called_morph& morph) {
                    morph.function = source.function;
                    return require(source.function.place != nullptr, values::Rhino_error::invalid);
                });
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_bend>) {
                const auto& args = source.bend;
                return build_from(
                    [&](ON_Line spine, ON_3dPoint through) {
                        return configure<CRhinoBendSpaceMorph>([&](CRhinoBendSpaceMorph& morph) {
                            morph.m_bStraightEnd = args.straight;
                            morph.m_bSymmetric = args.symmetric;
                            morph.SetNonAttenuated(args.non_attenuated);
                            return require(morph.SetSpine(spine) && morph.SetArc(through, args.angle_degrees) && morph.IsValid(), values::Rhino_error::invalid);
                        });
                    },
                    values::line_of(args.spine),
                    values::point_of(args.through));
            },
            [&](magic_enum::enum_constant<rhino_morph_kind_flow>) { return flow(source.flow); },
            [&](magic_enum::enum_constant<rhino_morph_kind_control>) {
                return values::as<ON_MorphControl>(source.control).and_then([](const ON_MorphControl& control) static {
                    auto owned = std::make_shared<Control_morph>(control);
                    return require(owned->control.GetCageMorph(owned->morph), values::Rhino_error::invalid).transform([&owned] {
                        const auto* const morph = &owned->morph;
                        return std::shared_ptr<const ON_SpaceMorph>{std::move(owned), morph};
                    });
                });
            }
        });
}

}

extern "C" rhino_status rhino_morph_create(const rhino_morph_definition* _Nullable parts, size_t count, rhino_morph* _Nullable* _Nonnull morph) noexcept {
    return values::boundary(borrowed(morph), [=] {
        return values::elements_of(parts, count)
            .and_then([](std::span<const rhino_morph_definition> given) static { return traverse(given, step_of); })
            .transform([](std::vector<std::shared_ptr<const ON_SpaceMorph>> steps) static { return std::make_unique<rhino_morph>(std::move(steps)); });
    });
}

extern "C" void rhino_morph_destroy(rhino_morph* _Nullable morph) noexcept { std::default_delete<rhino_morph>{}(morph); }

// --- [APPLICATION]

extern "C" rhino_status rhino_morph_apply(const rhino_morph* morph, rhino_morph_settings settings, ON_Geometry* _Nullable geometry, rhino_point* _Nullable points, size_t count) noexcept {
    return values::boundary(
        [&, subject = borrowed(geometry)](const rhino_morph& source) {
            return build_from(
                [&](double, std::span<rhino_point> rows) {
                    const Configured_morph chain{source, settings};
                    return require(!subject || subject->Morph(chain), values::Rhino_error::declined).transform([&] {
                        std::ranges::transform(rows, rows.begin(), [&chain](const rhino_point& point) { return std::bit_cast<rhino_point>(chain.MorphPoint(std::bit_cast<ON_3dPoint>(point))); });
                    });
                },
                values::valid(settings.tolerance),
                values::elements_of(points, count));
        },
        borrowed(morph));
}

// --- [LATTICES]

namespace {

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
        return require(visit(index % r, index / r % s, index / r / s, ON::homogeneous_rational, point.data()), values::Rhino_error::failed);
    });
}

auto write_cage(ON_NurbsCage& target, const rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    const auto& cage = definition.cage;
    const auto capacity = values::product_of(cage.cv_count, int{coordinates_per_point}).and_then([&cage](int size) {
        return require(std::ranges::min(cage.order) >= 2 && std::ranges::equal(cage.order, cage.cv_count, std::ranges::less_equal{}), values::Rhino_error::invalid).transform([size] { return size; });
    });
    return build_from(
        [&](int size, std::span<const double> points, std::span<const double> knots) {
            const auto offsets = knot_offsets(cage);
            const auto weights = points | std::views::drop(coordinates_per_point - 1U) | std::views::stride(coordinates_per_point);
            const auto& [order0, order1, order2] = cage.order;
            const auto& [r, s, t] = cage.cv_count;
            return require(std::cmp_equal(points.size(), size) && knots.size() == offsets.back(), values::Rhino_error::mismatched)
                .and_then([&] {
                    const bool rational = std::ranges::any_of(weights, std::bind_back(std::not_equal_to{}, 1.0));
                    return require(target.Create(int{axes.size()}, rational, order0, order1, order2, r, s, t), values::Rhino_error::out_of_memory);
                })
                .and_then([&] { return each_control(cage, points, [&target](auto... at) { return target.SetCV(at...); }); })
                .and_then([&] {
                    std::ranges::for_each(std::views::zip(std::span{target.m_knot}, offsets, offsets | std::views::drop(1)), [&knots](const auto& axis) {
                        const auto& [along, first, last] = axis;
                        std::ranges::copy(knots.subspan(first, last - first), along);
                    });
                    return require(target.IsValid(), values::Rhino_error::invalid);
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
    return require(world_to_unit.Invert(), values::Rhino_error::invalid).transform([&] {
        return ON_Xform::TranslationTransformation(along_r.Min(), along_s.Min(), along_t.Min()) * ON_Xform::DiagonalTransformation(along_r.Length(), along_s.Length(), along_t.Length())
               * world_to_unit;
    });
}

auto read_cage(const ON_NurbsCage& cage, const ON_Xform& world_to_parameter) -> std::expected<Lattice, values::Rhino_error> {
    const auto& [r, s, t] = cage.m_cv_count;
    Lattice read{.cage = {.world_to_parameter = std::bit_cast<rhino_xform>(world_to_parameter), .order = {cage.Order(0), cage.Order(1), cage.Order(2)}, .cv_count = {r, s, t}}};
    return require(std::cmp_equal(cage.Dimension(), axes.size()) && cage.IsValid(), values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(read.cage.cv_count, int{coordinates_per_point}); })
        .and_then([&](int capacity) {
            read.points.resize(static_cast<std::size_t>(capacity));
            return each_control(read.cage, std::span{read.points}, [&cage](auto... at) { return cage.GetCV(at...); });
        })
        .transform([&] {
            read.knots.reserve(knot_offsets(read.cage).back());
            std::ranges::for_each(axes, [&](std::size_t axis) { read.knots.append_range(std::views::counted(std::span{cage.m_knot}[axis], cage.KnotCount(static_cast<int>(axis)))); });
            return std::move(read);
        });
}

// --- [LOCALIZERS]

auto archived_localizers(std::span<const std::reference_wrapper<const ON_Localizer>> rows) -> std::expected<ON_SimpleArray<std::uint8_t>, values::Rhino_error> {
    const auto write = [rows](ON_BinaryArchive& archive) {
        return values::bounded_count<int>(rows.size()).and_then([&](int count) { return require(archive.WriteInt(count), values::Rhino_error::failed); }).and_then([&] {
            return each(rows, [&](const ON_Localizer& row) { return require(row.Write(archive), values::Rhino_error::failed); });
        });
    };
    return rows.empty() ? ON_SimpleArray<std::uint8_t>{} : values::with_archive(write, [](std::span<const std::uint8_t> bytes) static { return values::simple_array_of(bytes); });
}

auto restore_localizers(ON_MorphControl& control, std::span<const std::uint8_t> bytes) -> std::expected<void, values::Rhino_error> {
    const auto read = [&] {
        ON_Read3dmBufferArchive archive{bytes.size(), bytes.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
        int count{};
        return require(archive.ReadInt(&count) && count >= 0 && std::cmp_less_equal(count, bytes.size()) && (count == 0 || control.m_localizers.Reserve(static_cast<std::size_t>(count))),
            values::Rhino_error::invalid)
            .and_then([&] { return each(std::views::indices(count), [&](int) { return require(control.m_localizers.AppendNew().Read(archive), values::Rhino_error::invalid); }); });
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
    return require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), values::Rhino_error::invalid)
        .and_then(add)
        .and_then([](bool accepted) static { return require(accepted, values::Rhino_error::invalid); });
}

// --- [CONTROLS]

template <std::derived_from<ON_Geometry> Geometry>
auto pair_guides(const rhino_control_pair& pair, auto& origin, auto& target, std::span<ON_Interval> domains, auto whole) -> std::expected<void, values::Rhino_error> {
    return build_from(
        [&](const Geometry& from, const Geometry& to, std::span<const rhino_interval> given) {
            const auto stated = given | std::views::transform([](const rhino_interval& domain) static { return std::bit_cast<ON_Interval>(domain); });
            return require(given.empty() || given.size() == domains.size(), values::Rhino_error::mismatched)
                .and_then([&] {
                    return require(std::ranges::all_of(stated, [](const ON_Interval& domain) static { return domain.IsValid() && domain.IsIncreasing(); }) && from.GetNurbForm(origin) != 0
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
    return build_from(
        [&](double tolerance, std::span<const rhino_localizer> localizers, std::span<const std::uint8_t> opaque) {
            made->m_sporh_tolerance = tolerance;
            return shape_control(*made, definition)
                .and_then([&] { return require(made->IsValid(), values::Rhino_error::invalid); })
                .and_then([&] { return restore_localizers(*made, opaque); })
                .and_then([&] { return each(localizers, [&](const rhino_localizer& row) { return add_localizer(*made, row); }); })
                .transform([&] { return std::move(made); });
        },
        values::valid(definition.settings.tolerance),
        values::elements_of(definition.localizers, definition.localizer_count),
        values::elements_of(definition.opaque, definition.opaque_size));
}

template <std::derived_from<ON_Geometry> Geometry, std::size_t Count>
auto answer_pair(rhino_control_definition definition, const Geometry& origin, const Geometry& target, std::span<const ON_Interval, Count> domains, const rhino_rows& receiver, const rhino_rows& guides)
    -> std::expected<void, values::Rhino_error> {
    std::vector<std::unique_ptr<ON_Geometry>> copies;
    copies.push_back(std::make_unique<Geometry>(origin));
    copies.push_back(std::make_unique<Geometry>(target));
    const auto stated = domains | std::views::transform([](const ON_Interval& domain) static { return std::bit_cast<rhino_interval>(domain); }) | std::ranges::to<std::vector>();
    definition.shape.pair = {.origin = copies.front().get(), .target = copies.back().get(), .domains = stated.data(), .domain_count = stated.size()};
    return values::answer(receiver, definition).and_then([&] { return values::answer(guides, std::move(copies)); });
}

auto answer_cage(rhino_control_definition definition, const Lattice& lattice, const rhino_rows& receiver, const rhino_rows& guides) -> std::expected<void, values::Rhino_error> {
    definition.kind = rhino_control_kind_cage;
    definition.shape.cage = {
        .cage = lattice.cage, .homogeneous_points = lattice.points.data(), .coordinate_count = lattice.points.size(), .knots = lattice.knots.data(), .knot_count = lattice.knots.size()
    };
    return values::answer(receiver, definition).and_then([&guides] { return values::answer(guides, std::vector<std::unique_ptr<ON_Geometry>>{}); });
}

auto read_control(const ON_MorphControl& control, const rhino_rows& receiver, const rhino_rows& guides) -> std::expected<void, values::Rhino_error> {
    std::vector<rhino_localizer> decoded;
    std::vector<std::reference_wrapper<const ON_Localizer>> undecoded;
    std::ranges::for_each(control.m_localizers, [&](const ON_Localizer& row) {
        const auto known = decode_localizer(row);
        decoded.append_range(known);
        undecoded.append_range(known ? std::nullopt : std::optional{std::cref(row)});
    });
    return archived_localizers(undecoded).and_then([&](const ON_SimpleArray<std::uint8_t>& opaque) {
        const rhino_control_definition definition{
            .kind = static_cast<rhino_control_kind>(control.m_varient),
            .reserved = 0U,
            .settings = {.tolerance = control.m_sporh_tolerance, .preserve_structure = control.m_sporh_bPreserveStructure, .quick_preview = control.m_sporh_bQuickPreview, .reserved = {}},
            .shape = {},
            .localizers = decoded.data(),
            .localizer_count = decoded.size(),
            .opaque = opaque.Array(),
            .opaque_size = opaque.UnsignedCount()
        };
        return values::visit_enumerator(definition.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_control_kind_curves>) {
                    return answer_pair(definition, control.m_nurbs_curve0, control.m_nurbs_curve, std::span<const ON_Interval, 1>{&control.m_nurbs_curve_domain, 1U}, receiver, guides);
                },
                [&](magic_enum::enum_constant<rhino_control_kind_surfaces>) {
                    return answer_pair(definition, control.m_nurbs_surface0, control.m_nurbs_surface, std::span{control.m_nurbs_surface_domain}, receiver, guides);
                },
                [&](magic_enum::enum_constant<rhino_control_kind_cage>) {
                    return read_cage(control.m_nurbs_cage, control.m_nurbs_cage0).and_then([&](const Lattice& lattice) { return answer_cage(definition, lattice, receiver, guides); });
                }
            });
    });
}

}

extern "C" rhino_status rhino_morph_control_create(const rhino_control_definition* definition, ON_Geometry* _Nullable* _Nonnull control) noexcept {
    return values::boundary(borrowed(control), create_control, borrowed(definition));
}

extern "C" rhino_status rhino_morph_control_read(const ON_Geometry* geometry, rhino_rows control, rhino_rows guides) noexcept {
    return values::boundary(
        [](const ON_Geometry& lent, const rhino_rows& receiver, const rhino_rows& pair) static {
            const auto held = borrowed(ON_MorphControl::Cast(&lent));
            return held ? read_control(*held, receiver, pair) : values::as<ON_NurbsCage>(lent).and_then([&](const ON_NurbsCage& cage) {
                return frame_of(cage).and_then([&cage](const ON_Xform& world_to_parameter) { return read_cage(cage, world_to_parameter); }).and_then([&](const Lattice& lattice) {
                    return answer_cage({}, lattice, receiver, pair);
                });
            });
        },
        borrowed(geometry),
        values::receiver_of(control),
        values::receiver_of(guides));
}

}
