#include "rhino/modeling/surfaces.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/modeling/breps.h"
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

// --- [CONSTANTS] -----------------------------------------------------------------------

// --- [CROSSINGS]

constexpr values::Correspondence crossing_kinds{
    values::Row{.encoded = ON_SSX_EVENT::TYPE::transverse, .decoded = rhino_surface_crossing_kind_transverse},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::tangent, .decoded = rhino_surface_crossing_kind_tangent},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::overlap, .decoded = rhino_surface_crossing_kind_overlap},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::transverse_point, .decoded = rhino_surface_crossing_kind_transverse_point},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::tangent_point, .decoded = rhino_surface_crossing_kind_tangent_point}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOFTS]

auto loft_curve_of(const rhino_loft_section& section) -> std::expected<std::unique_ptr<const CRhinoLoftCurve>, values::Rhino_error> {
    return values::build_from(
        [&](const ON_Curve& curve,
            std::optional<std::reference_wrapper<ON_BrepTrim>> trim,
            std::optional<ON_Plane> plane) -> std::expected<std::unique_ptr<const CRhinoLoftCurve>, values::Rhino_error> {
            const auto seam = ON_IsValid(section.seam) ? std::optional{section.seam} : std::nullopt;
            return values::require(!seam || curve.Domain().Includes(*seam), values::Rhino_error::out_of_range)
                .and_then([&] { return values::require(!trim || trim->get().Edge() != nullptr, values::Rhino_error::mismatched); })
                .and_then([&] {
                    auto held = std::make_unique<CRhinoLoftCurve>();
                    held->m_curve = curve.DuplicateCurve();
                    return values::require(held->m_curve != nullptr, values::Rhino_error::out_of_memory).transform([&] -> std::unique_ptr<const CRhinoLoftCurve> {
                        held->m_trim = trim ? &trim->get() : nullptr;
                        std::ranges::for_each(seam, [&](double at) {
                            held->m_pick_t = at;
                            held->m_pick_point = curve.PointAt(at);
                        });
                        held->m_bClosed = curve.IsClosed();
                        held->m_bPlanar = plane.has_value() || curve.IsPlanar(&held->m_plane);
                        std::ranges::for_each(plane, [&](const ON_Plane& known) { held->m_plane = known; });
                        held->m_bRev = section.reversed;
                        return std::move(held);
                    });
                });
        },
        values::as<ON_Curve>(section.curve),
        values::decode_optional(section.brep == nullptr ? std::nullopt : std::optional<const rhino_loft_section&>{section},
            [](const rhino_loft_section& held) static {
                return values::as<ON_Brep>(held.brep).and_then([&held](const ON_Brep& brep) { return values::present(brep.Trim(held.trim), values::Rhino_error::out_of_range); });
            }),
        values::decode_optional(section.planar ? std::optional<const rhino_plane&>{section.plane} : std::nullopt, values::plane_of));
}

auto arguments_of(const rhino_loft& loft) -> std::expected<CArgsRhinoLoftEx, values::Rhino_error> {
    CArgsRhinoLoftEx arguments;
    const auto set_end = [&](const rhino_loft_end& end, auto condition, auto direction, auto match, auto use, auto point) {
        return values::build_from(
            [&](rhino_loft_condition decoded, rhino_tangent_direction tangent, std::optional<ON_3dPoint> through) {
                std::invoke(condition, arguments, static_cast<CArgsRhinoLoftEx::LoftEnds>(decoded));
                std::invoke(direction, arguments, static_cast<CArgsRhinoLoftEx::TangentDirection>(tangent));
                std::invoke(match, arguments, end.matches_tangent);
                std::invoke(use, arguments, through ? 1 : 0);
                std::ranges::for_each(through, [&](const ON_3dPoint& at) { std::invoke(point, arguments, at); });
            },
            values::enumerator_of(end.condition),
            values::enumerator_of(end.direction),
            values::decode_optional(end.has_point ? std::optional<const rhino_point&>{end.point} : std::nullopt, values::point_of));
    };
    return values::build_from(
        [&](double tolerance, double angle, rhino_loft_kind kind, rhino_loft_simplification method, std::optional<int> rebuild, std::optional<double> refit) {
            std::ranges::for_each(refit, [&](double accuracy) {
                CArgsRhinoLoft stated;
                stated.m_refit_tolerance = accuracy;
                arguments = stated;
            });
            arguments.SetTolerance(tolerance);
            arguments.SetAngleToleranceRadians(angle);
            arguments.SetLoftType(static_cast<enum CArgsRhinoLoftEx::LoftType>(kind));
            arguments.SetSimplifyMethod(static_cast<CArgsRhinoLoftEx::LoftSimplify>(method));
            arguments.SetClosed(loft.closed);
            arguments.SetSolid(loft.solid);
            arguments.SetSplitAtTangents(loft.splits_at_tangents);
            std::ranges::for_each(rebuild, [&](int count) { arguments.SetRebuildPointCount(count); });
        },
        values::positive(loft.tolerance),
        values::positive(loft.angle_tolerance),
        values::enumerator_of(loft.kind),
        values::enumerator_of(loft.simplification),
        values::decode_optional(loft.simplification == rhino_loft_simplification_rebuild ? std::optional<const int&>{loft.rebuild_points} : std::nullopt,
            [](int count) static { return values::require(count >= 2, values::Rhino_error::out_of_range).transform([count] { return count; }); }),
        values::decode_optional(loft.simplification == rhino_loft_simplification_refit ? std::optional<const double&>{loft.refit_tolerance} : std::nullopt, values::positive))
        .and_then([&] {
            return set_end(loft.start,
                &CArgsRhinoLoftEx::SetStartCondition,
                &CArgsRhinoLoftEx::SetStartTangentDirection,
                &CArgsRhinoLoftEx::SetMatchStartTangent,
                &CArgsRhinoLoftEx::SetUseStartPoint,
                &CArgsRhinoLoftEx::SetStartPoint);
        })
        .and_then([&] {
            return set_end(loft.end,
                &CArgsRhinoLoftEx::SetEndCondition,
                &CArgsRhinoLoftEx::SetEndTangentDirection,
                &CArgsRhinoLoftEx::SetMatchEndTangent,
                &CArgsRhinoLoftEx::SetUseEndPoint,
                &CArgsRhinoLoftEx::SetEndPoint);
        })
        .transform([&] { return arguments; });
}

auto make_loft(std::span<const rhino_loft_section> sections, CArgsRhinoLoftEx arguments, ON_SimpleArray<ON_Geometry*>& geometries) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_Geometry*> made;
    const auto discard = boost::scope::scope_exit{[&made] { std::ranges::for_each(made, std::default_delete<ON_Geometry>{}); }};
    return values::require(sections.size() >= 2U, values::Rhino_error::out_of_range)
        .and_then([&] { return values::traverse(sections, loft_curve_of); })
        .and_then([&](const std::vector<std::unique_ptr<const CRhinoLoftCurve>>& curves) {
            const bool start_edge = curves.front()->m_trim != nullptr;
            const bool end_edge = curves.back()->m_trim != nullptr;
            return values::require((start_edge || !arguments.MatchStartTangent()) && (end_edge || !arguments.MatchEndTangent()), values::Rhino_error::mismatched)
                .transform([&] {
                    arguments.SetAllowStartTangent(start_edge);
                    arguments.SetAllowEndTangent(end_edge);
                })
                .and_then([&] { return values::simple_array_of(curves, &std::unique_ptr<const CRhinoLoftCurve>::get); })
                .and_then([&](ON_SimpleArray<const CRhinoLoftCurve*> inputs) { return values::require(RhinoSdkLoftEx(arguments, inputs, made) && made.Count() > 0, values::Rhino_error::declined); });
        })
        .transform([&] { geometries = std::move(made); });
}

// --- [BLENDS]

auto blend(const ON_SimpleArray<const ON_Curve*>& boundaries, const rhino_multi_blend& options, ON_SimpleArray<ON_Geometry*>& result) -> std::expected<void, values::Rhino_error> {
    const ON_SimpleArray<const ON_Curve*> unconstrained;
    ON_SimpleArray<ON_Curve*> loop;
    ON_SimpleArray<int> loop_continuities;
    ON_SimpleArray<ON_Curve*> interior;
    ON_SimpleArray<ON_NurbsSurface*> patches;
    ON_SimpleArray<const ON_Curve*> edges;
    ON_wString refusal;
    const auto discard = boost::scope::scope_exit{[&] {
        std::ranges::for_each(loop, std::default_delete<ON_Curve>{});
        std::ranges::for_each(interior, std::default_delete<ON_Curve>{});
        std::ranges::for_each(patches, std::default_delete<ON_NurbsSurface>{});
    }};
    return values::require(boundaries.Count() >= 3 && ON_IsValidPositiveNumber(options.tolerance) && ON_IsValidPositiveNumber(options.angle_tolerance) && options.spans > 0 && options.continuity >= 0
                               && options.continuity <= 2,
        values::Rhino_error::out_of_range)
        .and_then([&] { return values::simple_array_of(std::views::repeat(options.continuity, boundaries.UnsignedCount())); })
        .and_then([&](const ON_SimpleArray<int>& continuities) {
            return values::require(RhCreateVariationalInput(boundaries, continuities, unconstrained, options.tolerance, options.angle_tolerance, loop, loop_continuities, interior, refusal),
                values::Rhino_error::declined);
        })
        .and_then([&] { return values::assign_range(edges, loop); })
        .and_then([&] {
            const auto make = [&](const auto&... center) {
                return values::require(RhinoMakeMultiBlend(edges, center..., options.tolerance, options.spans, options.continuity, patches), values::Rhino_error::declined);
            };
            const auto oriented = [&](auto generate) {
                const auto normal = std::bit_cast<ON_3dVector>(options.normal).UnitVector();
                return values::build_from(generate, values::point_of(options.center), values::require(normal.IsUnitVector(), values::Rhino_error::invalid).transform([&] { return normal; }));
            };
            return values::visit_enumerator(options.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_automatic>) { return make(); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_center>) { return values::point_of(options.center).and_then(make); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_center_and_normal>) { return oriented(make); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_refined>) {
                        return oriented([&](ON_3dPoint center, ON_3dVector normal) {
                            return values::require(RhinoMakeMultiBlend(edges,
                                                       center,
                                                       normal,
                                                       options.tolerance,
                                                       options.angle_tolerance,
                                                       options.curvature_relative_tolerance,
                                                       options.curvature_zero_tolerance,
                                                       options.spans,
                                                       options.max_refinements,
                                                       options.continuity,
                                                       patches),
                                values::Rhino_error::declined);
                        });
                    }
                });
        })
        .and_then([&] {
            return values::require(
                patches.Count() > 0 && std::ranges::all_of(patches, [](const ON_NurbsSurface* patch) { return patch != nullptr && patch->IsValid(); }), values::Rhino_error::invalid);
        })
        .and_then([&] { return values::assign_range(result, patches).transform([&] { patches.Empty(); }); });
}

// --- [FITS]

auto refit(const ON_Geometry& geometry, rhino_fit_kind kind, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto linearize = [&]<typename Geometry>(bool (*fit)(const Geometry&, double, Geometry&)) {
        return values::as<Geometry>(geometry).and_then(
            [&](const Geometry& source) { return values::modify(std::make_unique<Geometry>(), [&](Geometry& made) { return fit(source, tolerance, made); }); });
    };
    return values::visit_enumerator(kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_fit_kind_straighten>) {
                const auto brep = values::borrowed(ON_Brep::Cast(&geometry));
                const auto straighten_brep = [&](const ON_Brep& source) {
                    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)}, [&](ON_Brep& staged) {
                        return values::require(RhinoStraightenBrep(staged, tolerance) > 0, values::Rhino_error::declined).transform([&staged] { staged.SetTolerancesBoxesAndFlags(false); });
                    });
                };
                return brep ? straighten_brep(*brep) : values::as<ON_Surface>(geometry).and_then([&](const ON_Surface& surface) {
                    return values::modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [&](ON_Surface& staged) { return RhinoMakeG1Surface(staged, tolerance); });
                });
            },
            [&](magic_enum::enum_constant<rhino_fit_kind_linearize>) { return linearize(RhinoMakePiecewiseLinearSurface); },
            [&](magic_enum::enum_constant<rhino_fit_kind_polyline>) { return linearize(RhinoMakePiecewiseLinearCurve); }
        });
}

// --- [CROSSINGS]

auto crossing_of(ON_SSX_EVENT& event, ON_SimpleArray<ON_Curve*>& curves) -> rhino_surface_crossing {
    const bool curved = event.IsCurveEvent() || event.IsOverlapEvent();
    const auto harvest = [&](ON_Curve*& slot) {
        const auto transfer = [&] {
            const auto index = curves.Count();
            curves.Append(std::exchange(slot, nullptr));
            return index;
        };
        return curved && slot ? transfer() : -1;
    };
    const bool is_point = event.IsPointEvent();
    return {
        .point = is_point ? std::bit_cast<rhino_point>(event.m_point3d) : rhino_point{},
        .uv_a = is_point ? rhino_vector2d{.x = event.m_pointA.x, .y = event.m_pointA.y} : rhino_vector2d{},
        .uv_b = is_point ? rhino_vector2d{.x = event.m_pointB.x, .y = event.m_pointB.y} : rhino_vector2d{},
        .kind = crossing_kinds.decode(event.m_type).value_or(rhino_surface_crossing_kind_unknown),
        .curve_3d = harvest(event.m_curve3d),
        .curve_a = harvest(event.m_curveA),
        .curve_b = harvest(event.m_curveB)
    };
}

auto intersection(const ON_Surface& first, const ON_Surface& second, const rhino_surface_intersection& options, const rhino_rows& receiver, ON_SimpleArray<ON_Curve*>& curves)
    -> std::expected<void, values::Rhino_error> {
    const auto limit = [](bool restricted, const rhino_interval& span) static { return restricted ? std::optional{std::bit_cast<ON_Interval>(span)} : std::nullopt; };
    const std::array limits{limit(options.a.restrict_u, options.a.u), limit(options.a.restrict_v, options.a.v), limit(options.b.restrict_u, options.b.u), limit(options.b.restrict_v, options.b.v)};
    return values::require(ON_IsValidPositiveNumber(options.tolerance) && ON_IsValid(options.overlap) && ON_IsValid(options.fitting) && options.overlap >= 0.0
                               && (options.overlap == 0.0 || options.overlap >= options.tolerance) && options.fitting >= 0.0
                               && std::ranges::all_of(limits, [](const std::optional<ON_Interval>& held) static { return !held || held->IsIncreasing(); }),
        values::Rhino_error::invalid)
        .and_then([&] {
            ON_ClassArray<ON_SSX_EVENT> crossings;
            const auto count =
                std::apply([&](const auto&... held) { return first.IntersectSurface(&second, crossings, options.tolerance, options.overlap, options.fitting, (held ? &*held : nullptr)...); }, limits);
            const auto curved = [](const ON_SSX_EVENT& event) static { return event.IsCurveEvent() || event.IsOverlapEvent(); };
            const auto capacity = 3UZ * static_cast<std::size_t>(std::ranges::count_if(crossings, curved));
            ON_SimpleArray<ON_Curve*> output;
            const auto discard = boost::scope::scope_exit{[&output] { std::ranges::for_each(output, std::default_delete<ON_Curve>{}); }};
            return values::require(count == crossings.Count(), values::Rhino_error::failed)
                .and_then([&] { return values::bounded_count<int>(capacity); })
                .and_then([&](int) { return values::require(capacity == 0U || output.Reserve(capacity) != nullptr, values::Rhino_error::out_of_memory); })
                .transform([&] {
                    std::vector<rhino_surface_crossing> rows;
                    rows.reserve(crossings.UnsignedCount());
                    std::ranges::for_each(crossings, [&](ON_SSX_EVENT& event) { rows.push_back(crossing_of(event, output)); });
                    values::deliver(receiver, rows);
                    curves = std::move(output);
                });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [LOFTS]

extern "C" rhino_status rhino_loft_create(const rhino_loft* loft, const rhino_loft_section* sections, size_t count, void* geometries) noexcept {
    return values::boundary(
        [sections, count](const rhino_loft& stated, ON_SimpleArray<ON_Geometry*>& made) {
            return values::build_from([&](std::span<const rhino_loft_section> rows, const CArgsRhinoLoftEx& arguments) { return make_loft(rows, arguments, made); },
                values::elements_of(sections, count),
                arguments_of(stated));
        },
        values::borrowed(loft),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(geometries)));
}

// --- [BLENDS]

extern "C" rhino_status rhino_multi_blend_create(const void* boundaries, const rhino_multi_blend* blend, void* surfaces) noexcept {
    return values::boundary(modeling::blend,
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Curve*>*>(boundaries)),
        values::borrowed(blend),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

// --- [FITS]

extern "C" rhino_status rhino_fit_create(const void* geometry, rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit) noexcept {
    return values::boundary(values::borrowed(fit),
        [=] { return values::build_from([&](const ON_Geometry& lent, double accuracy) { return refit(lent, kind, accuracy); }, values::as<ON_Geometry>(geometry), values::positive(tolerance)); });
}

// --- [CROSSINGS]

extern "C" rhino_status rhino_surface_crossings_read(const void* first, const void* second, const rhino_surface_intersection* options, rhino_rows crossings, void* curves) noexcept {
    return values::boundary(
        [first, second](const rhino_surface_intersection& configuration, const rhino_rows& receiver, ON_SimpleArray<ON_Curve*>& out) {
            return values::build_from([&](const ON_Surface& source, const ON_Surface& target) { return intersection(source, target, configuration, receiver, out); },
                values::as<ON_Surface>(first),
                values::as<ON_Surface>(second));
        },
        values::borrowed(options),
        values::receiver_of(crossings),
        values::borrowed(static_cast<ON_SimpleArray<ON_Curve*>*>(curves)));
}

}
