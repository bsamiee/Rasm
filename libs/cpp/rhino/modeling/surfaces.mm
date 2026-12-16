#include "rhino/modeling/surfaces.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <limits>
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

// --- [LOFTS]

constexpr values::Correspondence loft_kinds{
    values::Row{.encoded = rhino_loft_kind_normal, .decoded = CArgsRhinoLoftEx::LoftType::Normal},
    values::Row{.encoded = rhino_loft_kind_loose, .decoded = CArgsRhinoLoftEx::LoftType::Loose},
    values::Row{.encoded = rhino_loft_kind_tight, .decoded = CArgsRhinoLoftEx::LoftType::Tight},
    values::Row{.encoded = rhino_loft_kind_straight, .decoded = CArgsRhinoLoftEx::LoftType::Straight},
    values::Row{.encoded = rhino_loft_kind_uniform, .decoded = CArgsRhinoLoftEx::LoftType::Uniform}
};

constexpr values::Correspondence loft_conditions{
    values::Row{.encoded = rhino_loft_condition_tight, .decoded = CArgsRhinoLoftEx::LoftEnds::Tight},
    values::Row{.encoded = rhino_loft_condition_straight, .decoded = CArgsRhinoLoftEx::LoftEnds::Straight},
    values::Row{.encoded = rhino_loft_condition_loose, .decoded = CArgsRhinoLoftEx::LoftEnds::Loose},
    values::Row{.encoded = rhino_loft_condition_natural, .decoded = CArgsRhinoLoftEx::LoftEnds::Natural},
    values::Row{.encoded = rhino_loft_condition_tangent, .decoded = CArgsRhinoLoftEx::LoftEnds::Tangent}
};

constexpr values::Correspondence loft_simplifications{
    values::Row{.encoded = rhino_loft_simplification_none, .decoded = CArgsRhinoLoftEx::LoftSimplify::None},
    values::Row{.encoded = rhino_loft_simplification_rebuild, .decoded = CArgsRhinoLoftEx::LoftSimplify::Rebuild},
    values::Row{.encoded = rhino_loft_simplification_refit, .decoded = CArgsRhinoLoftEx::LoftSimplify::Refit}
};

constexpr values::Correspondence tangent_directions{
    values::Row{.encoded = rhino_tangent_direction_automatic, .decoded = CArgsRhinoLoftEx::TangentDirection::Automatic},
    values::Row{.encoded = rhino_tangent_direction_isocurve, .decoded = CArgsRhinoLoftEx::TangentDirection::Isocurve},
    values::Row{.encoded = rhino_tangent_direction_perpendicular, .decoded = CArgsRhinoLoftEx::TangentDirection::Perpendicular}
};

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
            [&](CArgsRhinoLoftEx::LoftEnds decoded, CArgsRhinoLoftEx::TangentDirection tangent, std::optional<ON_3dPoint> through) {
                std::invoke(condition, arguments, decoded);
                std::invoke(direction, arguments, tangent);
                std::invoke(match, arguments, end.matches_tangent);
                std::invoke(use, arguments, end.has_point ? 1 : 0);
                std::ranges::for_each(through, [&](const ON_3dPoint& at) { std::invoke(point, arguments, at); });
            },
            loft_conditions.decode(end.condition),
            tangent_directions.decode(end.direction),
            values::decode_optional(end.has_point ? std::optional<const rhino_point&>{end.point} : std::nullopt, values::point_of));
    };
    return values::build_from(
        [&](double tolerance, double angle_tolerance, double refit_tolerance, enum CArgsRhinoLoftEx::LoftType kind, CArgsRhinoLoftEx::LoftSimplify simplification) {
            arguments.SetTolerance(tolerance);
            arguments.SetAngleToleranceRadians(angle_tolerance);
            arguments.SetLoftType(kind);
            arguments.SetSimplifyMethod(simplification);
            arguments.SetClosed(loft.closed);
            arguments.SetSolid(loft.solid);
            arguments.SetSplitAtTangents(loft.splits_at_tangents);
            switch (simplification) {
            case CArgsRhinoLoftEx::LoftSimplify::None:
                return std::expected<void, values::Rhino_error>{};
            case CArgsRhinoLoftEx::LoftSimplify::Rebuild:
                arguments.SetRebuildPointCount(loft.rebuild_points);
                return std::expected<void, values::Rhino_error>{};
            case CArgsRhinoLoftEx::LoftSimplify::Refit:
                // The SDK clamps refit tolerance against the active document's absolute tolerance.
                return values::require(RhinoApp().ActiveDoc() != nullptr, values::Rhino_error::missing).transform([&] { arguments.SetRefitTolerance(refit_tolerance); });
            }
            std::unreachable();
        },
        values::positive(loft.tolerance),
        values::positive(loft.angle_tolerance),
        values::positive(loft.refit_tolerance),
        loft_kinds.decode(loft.kind),
        loft_simplifications.decode(loft.simplification))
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
            return values::visit_enumerator(options.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_automatic>) { return make(); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_center>) { return values::point_of(options.center).and_then(make); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_center_and_normal>) {
                        const auto normal = std::bit_cast<ON_3dVector>(options.normal).UnitVector();
                        return values::build_from(make, values::point_of(options.center), values::require(normal.IsUnitVector(), values::Rhino_error::invalid).transform([&] { return normal; }));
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
    return values::visit_enumerator(kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_fit_kind_straighten>) {
                const auto brep = values::borrowed(ON_Brep::Cast(&geometry));
                const auto straighten_brep = [&](const ON_Brep& source) {
                    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)}, [&](ON_Brep& staged) {
                        const auto finish = [&staged] {
                            staged.SetTolerancesBoxesAndFlags(false);
                            return true;
                        };
                        return RhinoStraightenBrep(staged, tolerance) > 0 && finish();
                    });
                };
                return brep ? straighten_brep(*brep) : values::as<ON_Surface>(geometry).and_then([&](const ON_Surface& surface) {
                    return values::modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [&](ON_Surface& staged) { return RhinoMakeG1Surface(staged, tolerance); });
                });
            },
            [&](magic_enum::enum_constant<rhino_fit_kind_linearize>) {
                return values::as<ON_NurbsSurface>(geometry).and_then([&](const ON_NurbsSurface& surface) {
                    return values::modify(std::make_unique<ON_NurbsSurface>(), [&](ON_NurbsSurface& made) { return RhinoMakePiecewiseLinearSurface(surface, tolerance, made); });
                });
            },
            [&](magic_enum::enum_constant<rhino_fit_kind_polyline>) {
                return values::as<ON_NurbsCurve>(geometry).and_then([&](const ON_NurbsCurve& curve) {
                    return values::modify(std::make_unique<ON_NurbsCurve>(), [&](ON_NurbsCurve& made) { return RhinoMakePiecewiseLinearCurve(curve, tolerance, made); });
                });
            }
        });
}

// --- [CROSSINGS]

auto crossing_of(const ON_SSX_EVENT& event, int curve_index) -> rhino_surface_crossing {
    const bool is_point = event.IsPointEvent();
    return {
        .point = is_point ? std::bit_cast<rhino_point>(event.m_point3d) : rhino_point{},
        .uv_a = is_point ? rhino_vector2d{.x = event.m_pointA.x, .y = event.m_pointA.y} : rhino_vector2d{},
        .uv_b = is_point ? rhino_vector2d{.x = event.m_pointB.x, .y = event.m_pointB.y} : rhino_vector2d{},
        .kind = crossing_kinds.decode(event.m_type).value_or(rhino_surface_crossing_kind_unknown),
        .curve_index = event.IsCurveEvent() ? curve_index : -1
    };
}

auto intersection(const ON_Surface& first, const ON_Surface& second, const rhino_surface_intersection& options, const rhino_rows& receiver, ON_SimpleArray<ON_Curve*>& curves)
    -> std::expected<void, values::Rhino_error> {
    const auto limit = [](bool restricted, const rhino_interval& span) static { return restricted ? std::optional{std::bit_cast<ON_Interval>(span)} : std::nullopt; };
    const std::array limits{limit(options.a.restrict_u, options.a.u), limit(options.a.restrict_v, options.a.v), limit(options.b.restrict_u, options.b.u), limit(options.b.restrict_v, options.b.v)};
    return values::require(ON_IsValidPositiveNumber(options.tolerance) && ON_IsValid(options.overlap) && ON_IsValid(options.fitting) && (options.overlap <= 0.0 || options.overlap >= options.tolerance)
                               && std::ranges::all_of(limits, [](const std::optional<ON_Interval>& held) static { return !held || held->IsIncreasing(); }),
        values::Rhino_error::invalid)
        .and_then([&] {
            ON_ClassArray<ON_SSX_EVENT> crossings;
            const auto count =
                std::apply([&](const auto&... held) { return first.IntersectSurface(&second, crossings, options.tolerance, options.overlap, options.fitting, (held ? &*held : nullptr)...); }, limits);
            constexpr std::array components{&ON_SSX_EVENT::m_curve3d, &ON_SSX_EVENT::m_curveA, &ON_SSX_EVENT::m_curveB};
            auto curve_events = crossings | std::views::filter(&ON_SSX_EVENT::IsCurveEvent);
            const auto curve_count = static_cast<std::size_t>(std::ranges::distance(curve_events));
            ON_SimpleArray<ON_Curve*> output;
            return values::require(count == crossings.Count()
                                       && std::ranges::all_of(curve_events,
                                           [&components](const ON_SSX_EVENT& event) { return std::ranges::all_of(components, [&event](auto curve) { return event.*curve != nullptr; }); }),
                values::Rhino_error::failed)
                .and_then([&] { return values::require(curve_count <= static_cast<std::size_t>(std::numeric_limits<int>::max()) / components.size(), values::Rhino_error::out_of_range); })
                .and_then([&] { return values::require(curve_count == 0U || output.Reserve(curve_count * components.size()) != nullptr, values::Rhino_error::out_of_memory); })
                .transform([&] {
                    std::vector<rhino_surface_crossing> rows;
                    rows.reserve(crossings.UnsignedCount());
                    const auto append_curves = [&](const ON_SSX_EVENT& event) { std::ranges::for_each(components, [&](auto curve) { output.Append(event.*curve); }); };
                    constexpr auto skip = [](const ON_SSX_EVENT&) static noexcept {};
                    std::ranges::for_each(crossings, [&](const ON_SSX_EVENT& event) {
                        rows.push_back(crossing_of(event, output.Count()));
                        event.IsCurveEvent() ? append_curves(event) : skip(event);
                    });
                    values::deliver(receiver, rows);
                    std::ranges::for_each(curve_events, [&](ON_SSX_EVENT& event) { std::ranges::for_each(components, [&](auto curve) { event.*curve = nullptr; }); });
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
