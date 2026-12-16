#include "rhino/modeling/breps.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence tangent_modes{
    values::Row{.encoded = rhino_tangent_direction_automatic, .decoded = CRhinoPolyEdge::tmAuto},
    values::Row{.encoded = rhino_tangent_direction_isocurve, .decoded = CRhinoPolyEdge::tmIsoDir},
    values::Row{.encoded = rhino_tangent_direction_perpendicular, .decoded = CRhinoPolyEdge::tmPerp}
};

// --- [MODELS] --------------------------------------------------------------------------

class Reparameterized_surface final : public ON_SurfaceProxy {
public:
    using ON_SurfaceProxy::ON_SurfaceProxy;

    auto GetNurbForm(ON_NurbsSurface& nurbs, double tolerance) const -> int override {
        const int form = ON_SurfaceProxy::GetNurbForm(nurbs, tolerance);
        return form == 1 ? 2 : form;
    }
};

struct Decoded_constraint {
    ON_BendFaceConstraint constraint;
    std::optional<int> trim{};
    std::array<std::optional<int>, 2> sides{};
    std::optional<int> pin{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename State, typename Step>
auto converge(State seed, Step step) -> std::expected<void, values::Rhino_error> {
    auto current = std::expected<std::optional<State>, values::Rhino_error>{std::move(seed)};
    while (current.has_value() && current->has_value()) {
        current = std::invoke(step, std::move(**current));
    }
    return current.transform([](const std::optional<State>&) static noexcept {});
}

// --- [EDGE_CHAINS]

auto append_trim(CRhinoPolyEdge& polyedge, const ON_Brep& brep, rhino_edge_link link) -> std::expected<void, values::Rhino_error> {
    const auto* const trim = brep.Trim({ON_COMPONENT_INDEX::brep_trim, link.trim});
    return values::require(trim != nullptr && trim->Edge() != nullptr, values::Rhino_error::out_of_range).and_then([&] {
        auto segment = std::make_unique<CRhinoPolyEdgeSegment>();
        return values::require(segment->Create(trim) && (!link.reversed || segment->Reverse()) && polyedge.Append(segment.get()) && segment.release() != nullptr, values::Rhino_error::declined);
    });
}

auto sample_tangents(const CRhinoPolyEdge& polyedge, double normalized) -> std::expected<rhino_edge_tangents, values::Rhino_error> {
    const auto parameter = polyedge.Domain().ParameterAt(normalized);
    ON_3dPoint surface_point{ON_3dPoint::NanPoint};
    std::array<ON_3dVector, 11> vectors{};
    auto& [tangent, binormal, isocurve, surface_tangent, normal, curvature, du, dv, duu, duv, dvv] = vectors;
    const bool sampled = polyedge.EvaluateTangents(parameter, surface_point, tangent, binormal, isocurve, normal) && polyedge.EvSrfTangent(parameter, surface_point, surface_tangent, normal)
                         && polyedge.EvSrfNormalCurvature(parameter, surface_tangent, curvature, normal) && polyedge.EvSrfDerivatives(parameter, surface_point, du, dv, duu, duv, dvv);
    return values::require(sampled, values::Rhino_error::declined).transform([&] {
        const auto uv = polyedge.SurfaceParameter(parameter);
        const auto* const face = polyedge.FaceAt(parameter);
        const auto* const edge = polyedge.EdgeAt(parameter);
        return rhino_edge_tangents{
            .point = std::bit_cast<rhino_point>(surface_point),
            .tangent = std::bit_cast<rhino_vector>(tangent),
            .binormal = std::bit_cast<rhino_vector>(binormal),
            .isocurve = std::bit_cast<rhino_vector>(isocurve),
            .surface_tangent = std::bit_cast<rhino_vector>(surface_tangent),
            .normal = std::bit_cast<rhino_vector>(normal),
            .normal_curvature = std::bit_cast<rhino_vector>(curvature),
            .du = std::bit_cast<rhino_vector>(du),
            .dv = std::bit_cast<rhino_vector>(dv),
            .duu = std::bit_cast<rhino_vector>(duu),
            .duv = std::bit_cast<rhino_vector>(duv),
            .dvv = std::bit_cast<rhino_vector>(dvv),
            .uv = {.x = uv.x, .y = uv.y},
            .face = face == nullptr ? -1 : face->m_face_index,
            .edge = edge == nullptr ? -1 : edge->m_edge_index
        };
    });
}

auto chain_tangents(const ON_Brep& brep, std::span<const rhino_edge_link> chain, double normalized, rhino_tangent_direction direction) -> std::expected<rhino_edge_tangents, values::Rhino_error> {
    return values::require(!chain.empty() && ON_IsValid(normalized) && normalized >= 0.0 && normalized <= 1.0, values::Rhino_error::out_of_range)
        .and_then([&] { return tangent_modes.decode(direction); })
        .and_then([&](CRhinoPolyEdge::eTanMode mode) {
            CRhinoPolyEdge polyedge;
            polyedge.SetSrfTangentMode(mode);
            return values::each(chain, [&](rhino_edge_link link) { return append_trim(polyedge, brep, link); }).and_then([&] { return sample_tangents(polyedge, normalized); });
        });
}

// --- [STAGING]

template <std::predicate<ON_Brep&> Edit>
auto staged(const ON_Brep& source, Edit edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)}, [&edit](ON_Brep& edited) {
        const bool changed = std::invoke(edit, edited) && edited.Compact();
        edited.SetTolerancesBoxesAndFlags();
        return changed;
    }).and_then([](std::unique_ptr<ON_Geometry> edited) { return values::require(edited->IsValid(), values::Rhino_error::invalid).transform([&] { return std::move(edited); }); });
}

// --- [COMBINATION]

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    std::ranges::for_each(std::views::indices(components.Count()), [&](int index) { components[index].*user = ON_U{.i = marks[static_cast<std::size_t>(index)]}; });
}

auto edge_separation(const ON_BrepEdge& edge, const ON_BrepEdge& original, double join_tolerance) -> double {
    const auto start = edge.PointAtStart();
    const auto end = edge.PointAtEnd();
    const auto old_start = original.PointAtStart();
    const auto old_end = original.PointAtEnd();
    const auto endpoints = std::min(std::max(start.DistanceTo(old_start), end.DistanceTo(old_end)), std::max(start.DistanceTo(old_end), end.DistanceTo(old_start)));
    const auto interior = [&] {
        ON_Line minimum = ON_Line::NanLine;
        ON_Line maximum = ON_Line::NanLine;
        const bool measured = ON_Curve::GetCurveSeparation(edge, edge.Domain(), original, original.Domain(), minimum, nullptr, nullptr, maximum, nullptr, nullptr);
        return measured && maximum.from.IsValid() && maximum.to.IsValid() ? maximum.Length() : join_tolerance;
    };
    return edge.IsLinear(0.0) && original.IsLinear(0.0) ? endpoints : std::max(endpoints, interior());
}

auto joined_edge_tolerance(const ON_BrepEdge& edge, const ON_Brep& original, double join_tolerance) -> std::expected<double, values::Rhino_error> {
    const auto measure = [&](const ON_BrepEdge& source) { return source.m_tolerance + (source.m_edge_index == edge.m_edge_index ? 0.0 : edge_separation(edge, source, join_tolerance)); };
    const auto from_trim = [&](int index) {
        return values::present(original.Trim(index), values::Rhino_error::failed)
            .and_then([](const ON_BrepTrim& trim) static { return values::present(trim.Edge(), values::Rhino_error::failed); })
            .transform(measure);
    };
    return std::ranges::fold_left(edge.m_ti, std::expected<double, values::Rhino_error>{0.0}, [&](auto held, int trim) {
        return held.and_then([&](double bound) {
            return from_trim(trim).and_then([&](double distance) { return values::require(ON_IsValid(distance), values::Rhino_error::failed).transform([&] { return std::max(bound, distance); }); });
        });
    });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance, bool& whole)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::require(vertex_marks.size() == brep.m_V.UnsignedCount() && edge_marks.size() == brep.m_E.UnsignedCount(), values::Rhino_error::mismatched)
        .and_then([&] { return values::require(brep.IsValid(), values::Rhino_error::invalid); })
        .and_then([&] {
            auto owned = std::make_unique<ON_Brep>(brep);
            auto& combined = *owned;
            mark(combined.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
            mark(combined.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
            const bool all = RhinoBrepCombineMarkedVerticesAndEdges(combined, tolerance, false);
            constexpr auto deleted = [](int index) static { return index < 0; };
            const bool changed = std::ranges::any_of(combined.m_V, deleted, &ON_BrepVertex::m_vertex_index) || std::ranges::any_of(combined.m_E, deleted, &ON_BrepEdge::m_edge_index);
            auto seams = combined.m_E | std::views::filter([](const ON_BrepEdge& edge) static { return edge.m_edge_index >= 0 && edge.TrimCount() > 1 && edge.m_tolerance < 0; });
            const auto repair = [&](ON_BrepEdge& edge) {
                return combined.SetEdgeTolerance(edge) && edge.m_tolerance >= 0 ? std::expected<void, values::Rhino_error>{}
                                                                                : joined_edge_tolerance(edge, brep, tolerance).transform([&](double bound) { edge.m_tolerance = bound; });
            };
            return values::require(changed, values::Rhino_error::declined)
                .and_then([&] { return values::each(seams, repair); })
                .and_then([&] {
                    combined.Compact();
                    combined.SetTolerancesBoxesAndFlags(true);
                    return values::require(combined.IsValid(), values::Rhino_error::invalid);
                })
                .transform([&] {
                    whole = all;
                    return std::move(owned);
                });
        });
}

// --- [BENDING]

auto side_of(const rhino_bend_constraint& row) -> std::expected<ON_Surface::ISO, values::Rhino_error> {
    constexpr std::array sides{ON_Surface::W_iso, ON_Surface::S_iso, ON_Surface::E_iso, ON_Surface::N_iso};
    const auto found = std::ranges::find(sides, row.trim_or_side, [](ON_Surface::ISO side) static { return static_cast<int>(side); });
    return found == sides.end() ? std::unexpected{values::Rhino_error::invalid} : std::expected<ON_Surface::ISO, values::Rhino_error>{*found};
}

auto trim_of(const ON_BrepFace& face, const rhino_bend_constraint& row) -> std::expected<std::reference_wrapper<const ON_BrepTrim>, values::Rhino_error> {
    const auto* const attached = face.Brep()->Trim({ON_COMPONENT_INDEX::brep_trim, row.trim_or_side});
    return values::present(attached != nullptr && attached->Face() == &face ? attached : nullptr, values::Rhino_error::out_of_range);
}

auto paired_sides(ON_Surface::ISO side) -> std::array<std::optional<int>, 2> {
    const bool along_u = side == ON_Surface::W_iso || side == ON_Surface::E_iso;
    return {along_u ? static_cast<int>(ON_Surface::W_iso) : static_cast<int>(ON_Surface::S_iso), along_u ? static_cast<int>(ON_Surface::E_iso) : static_cast<int>(ON_Surface::N_iso)};
}

auto constraint_of(const ON_BrepFace& face, double tolerance, const rhino_bend_constraint& row, int position) -> std::expected<Decoded_constraint, values::Rhino_error> {
    const auto accepted = [](bool set, Decoded_constraint decoded) static -> std::expected<Decoded_constraint, values::Rhino_error> {
        return values::require(set, values::Rhino_error::invalid).transform([&] { return decoded; });
    };
    return values::visit_enumerator(row.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_trim_curve>) {
                return values::build_from(
                    [&](const ON_BrepTrim& trim, const ON_Curve& curve) {
                        ON_BendFaceConstraint held;
                        return accepted(held.SetCurveConstraint(&trim, &curve, tolerance), {.constraint = held, .trim = row.trim_or_side});
                    },
                    trim_of(face, row),
                    values::as<ON_Curve>(row.geometry));
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_trim_surface>) {
                return values::build_from(
                    [&](const ON_BrepTrim& trim, const ON_Surface& surface) {
                        ON_BendFaceConstraint held;
                        return accepted(held.SetSurfaceConstraint(&trim, &surface, tolerance), {.constraint = held, .trim = row.trim_or_side});
                    },
                    trim_of(face, row),
                    values::as<ON_Surface>(row.geometry));
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_side_curve>) {
                return values::build_from(
                    [&](ON_Surface::ISO side, const ON_Curve& curve) {
                        ON_BendFaceConstraint held;
                        return accepted(held.SetSurfaceSideConstraint(side, &curve, tolerance), {.constraint = held, .sides = {static_cast<int>(side), std::nullopt}});
                    },
                    side_of(row),
                    values::as<ON_Curve>(row.geometry));
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_side_surface>) {
                return values::build_from(
                    [&](ON_Surface::ISO side, const ON_Surface& surface) {
                        ON_BendFaceConstraint held;
                        return accepted(held.SetSurfaceSideConstraint(side, &surface, tolerance), {.constraint = held, .sides = {static_cast<int>(side), std::nullopt}});
                    },
                    side_of(row),
                    values::as<ON_Surface>(row.geometry));
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_point>) {
                return values::require(face.Domain(0).Includes(row.uv.x) && face.Domain(1).Includes(row.uv.y), values::Rhino_error::out_of_range)
                    .and_then([&] { return values::point_of(row.point); })
                    .and_then([&](ON_3dPoint point) {
                        ON_BendFaceConstraint held;
                        return accepted(held.SetPointConstraint(row.uv.x, row.uv.y, point), {.constraint = held, .pin = position});
                    });
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_singular_side>) {
                return values::build_from(
                    [&](ON_Surface::ISO side, ON_3dPoint point) {
                        ON_BendFaceConstraint held;
                        return accepted(held.SetSingularConstraint(side, point), {.constraint = held, .sides = {static_cast<int>(side), std::nullopt}});
                    },
                    side_of(row),
                    values::point_of(row.point));
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_closed_side>) {
                return side_of(row).and_then([&](ON_Surface::ISO side) {
                    ON_BendFaceConstraint held;
                    return accepted(held.SetClosedSurfaceConstraint(side), {.constraint = held, .sides = paired_sides(side)});
                });
            },
            [&](magic_enum::enum_constant<rhino_bend_constraint_kind_seam>) {
                return side_of(row).and_then([&](ON_Surface::ISO side) {
                    ON_BendFaceConstraint held;
                    return accepted(held.SetSurfaceSeamFromEndsConstraint(side), {.constraint = held, .sides = paired_sides(side)});
                });
            }
        });
}

auto bend_face(const ON_BrepFace& face, std::span<const rhino_bend_constraint> rows, double tolerance, double time_limit, std::invocable auto now)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    ON_Brep staged{*face.Brep()};
    auto& bent = staged.m_F[face.m_face_index];
    const auto surface = values::borrowed(bent.SurfaceOf());
    const auto attach = [&] {
        auto proxy = std::make_unique<Reparameterized_surface>(&*surface);
        const int index = staged.AddSurface(proxy.get());
        return values::require(index >= 0 && proxy.release() != nullptr && bent.ChangeSurface(index, false), values::Rhino_error::failed);
    };

    ON_SimpleArray<ON_BendFaceConstraint> constraints;
    std::vector<int> pins;
    std::set<int> trims;
    std::set<int> sides;
    const auto append = [&](const rhino_bend_constraint& row) {
        return constraint_of(bent, tolerance, row, constraints.Count()).transform([&](const Decoded_constraint& decoded) {
            std::ranges::for_each(decoded.trim, [&](int trim) { trims.insert(trim); });
            std::ranges::for_each(decoded.sides | std::views::join, [&](int side) { sides.insert(side); });
            std::ranges::for_each(decoded.pin, [&](int pin) { pins.push_back(pin); });
            constraints.Append(decoded.constraint);
        });
    };
    const auto hold_boundary = [&] {
        auto boundary = staged.m_T | std::views::filter([&](const ON_BrepTrim& trim) {
            return trim.Face() == &bent && (trim.m_type == ON_BrepTrim::boundary || trim.m_type == ON_BrepTrim::mated) && !trims.contains(trim.m_trim_index)
                   && !sides.contains(static_cast<int>(trim.m_iso));
        });
        return values::each(boundary, [&](const ON_BrepTrim& trim) {
            ON_BendFaceConstraint held{};
            const auto edge = values::borrowed(trim.Edge());
            return values::require(edge && held.SetCurveConstraint(&trim, &*edge, tolerance), values::Rhino_error::invalid).transform([&] {
                held.m_rev_curve_constraint = trim.m_bRev3d ? 1U : 0U;
                constraints.Append(held);
            });
        });
    };

    std::unique_ptr<ON_NurbsSurface> start{ON_NurbsSurface::New()};
    const auto prepare = [&] {
        return values::require(
            surface->GetNurbForm(*start) > 0 && (pins.empty() || (start->IncreaseDegree(0, std::max(start->Degree(0), 3)) && start->IncreaseDegree(1, std::max(start->Degree(1), 3)))),
            values::Rhino_error::failed);
    };
    const auto locate = [&](int index) {
        const auto& uv = rows[static_cast<std::size_t>(index)].uv;
        return values::filled(
            ON_2dPoint::NanPoint, values::Rhino_error::failed, [&](ON_2dPoint& at) { return surface->GetNurbFormParameterFromSurfaceParameter(uv.x, uv.y, &at.x, &at.y) && at.IsValid(); });
    };
    const auto knot = [&](int direction, double at) {
        return values::elements_of(start->Knot(direction), static_cast<std::size_t>(start->KnotCount(direction))).and_then([&](std::span<const double> knots) {
            return values::require(!start->Domain(direction).Includes(at, true) || std::ranges::binary_search(knots, at) || start->InsertKnot(direction, at, 1), values::Rhino_error::failed);
        });
    };
    const auto refine = [&](const std::vector<ON_2dPoint>& parameters) {
        return values::each(parameters, [&](const ON_2dPoint& at) { return knot(0, at.x).and_then([&] { return knot(1, at.y); }); });
    };
    const auto solve = [&](const std::vector<ON_2dPoint>& parameters) -> std::expected<void, values::Rhino_error> {
        const auto began = now();
        return converge(ON_UNSET_POSITIVE_VALUE, [&](double previous) -> std::expected<std::optional<double>, values::Rhino_error> {
            const auto remaining = time_limit > 0.0 ? time_limit - std::chrono::duration<double>(now() - began).count() : 0.0;
            return values::require(
                (time_limit <= 0.0 || remaining > 0.0) && ON_BendBrepFace(bent, constraints, tolerance, remaining, start.get()) == start.get() && start->IsValid(), values::Rhino_error::declined)
                .and_then([&] {
                    const auto misses =
                        std::views::zip_transform(
                            [&](int index, const ON_2dPoint& uv) { return std::bit_cast<ON_3dPoint>(rows[static_cast<std::size_t>(index)].point) - start->PointAt(uv.x, uv.y); }, pins, parameters)
                        | std::ranges::to<std::vector>();
                    return values::require(std::ranges::all_of(misses, &ON_3dVector::IsValid), values::Rhino_error::failed).and_then([&] -> std::expected<std::optional<double>, values::Rhino_error> {
                        const auto maximum = std::ranges::fold_left(misses | std::views::transform(&ON_3dVector::Length), 0.0, std::ranges::max);
                        const auto advance = [&] {
                            std::ranges::for_each(std::views::zip(pins, misses), [&](const auto& pin) {
                                const auto& [index, miss] = pin;
                                auto& constraint = constraints[index];
                                constraint.m_point = constraint.m_point + miss;
                            });
                            return std::expected<std::optional<double>, values::Rhino_error>{std::optional{maximum}};
                        };
                        return maximum <= tolerance              ? std::expected<std::optional<double>, values::Rhino_error>{std::nullopt}
                               : maximum + tolerance >= previous ? std::unexpected{values::Rhino_error::declined}
                                                                 : advance();
                    });
                });
        });
    };

    const auto upper = rows.size() + staged.m_T.UnsignedCount();
    return values::require(!rows.empty() && ON_IsValid(time_limit) && time_limit >= 0.0 && std::in_range<int>(upper), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(surface.has_value(), values::Rhino_error::invalid); })
        .and_then([&] { return values::require(start != nullptr && constraints.Reserve(upper) != nullptr, values::Rhino_error::out_of_memory); })
        .and_then(attach)
        .and_then([&] { return values::each(rows, append); })
        .and_then(hold_boundary)
        .and_then(prepare)
        .and_then([&] { return values::traverse(pins, locate); })
        .and_then([&](const std::vector<ON_2dPoint>& parameters) { return refine(parameters).and_then([&] { return solve(parameters); }); })
        .and_then([&] { return values::adopt(std::move(start)); });
}

// --- [EDITS]

auto perform_edit(const ON_Brep& brep, const rhino_brep_edit& edit, std::optional<bool&> complete, std::invocable auto now) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    bool whole{true};
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_collapse_edge>) {
                const auto& [edge, vertex, close_gap, _] = edit.data.collapse;
                return values::require(brep.Edge({ON_COMPONENT_INDEX::brep_edge, edge}) != nullptr && (vertex == -1 || brep.Vertex({ON_COMPONENT_INDEX::brep_vertex, vertex}) != nullptr),
                    values::Rhino_error::out_of_range)
                    .and_then([&] { return staged(brep, [&](ON_Brep& edited) { return edited.CollapseEdge(edge, close_gap, vertex); }); });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_disconnect_edge>) {
                return values::require(brep.Edge({ON_COMPONENT_INDEX::brep_edge, edit.data.edge}) != nullptr, values::Rhino_error::out_of_range).and_then([&] {
                    return staged(brep, [&](ON_Brep& edited) { return edited.DisconnectEdgeFaces(edit.data.edge); });
                });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_unnest>) {
                const auto& unnest = edit.data.unnest;
                return values::enumerator_of(unnest.curves).and_then([&](rhino_unnest_curves curves) {
                    return staged(
                        brep, [&](ON_Brep& edited) { return edited.RemoveNesting(unnest.extract_single_segments, curves != rhino_unnest_curves_trims, curves != rhino_unnest_curves_edges); });
                });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_combine>) {
                const auto& [vertex_marks, edge_marks, vertex_count, edge_count, tolerance] = edit.data.combine;
                return values::build_from(
                    [&](std::span<const std::int32_t> vertices, std::span<const std::int32_t> edges, double accuracy) { return combine_topology(brep, vertices, edges, accuracy, whole); },
                    values::elements_of(vertex_marks, vertex_count),
                    values::elements_of(edge_marks, edge_count),
                    values::positive(tolerance));
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_bend_face>) {
                const auto& [constraints, constraint_count, tolerance, seconds, face, _] = edit.data.bend;
                return values::build_from([&](const ON_BrepFace& bent, std::span<const rhino_bend_constraint> rows, double accuracy) { return bend_face(bent, rows, accuracy, seconds, now); },
                    values::present(brep.Face({ON_COMPONENT_INDEX::brep_face, face}), values::Rhino_error::out_of_range),
                    values::elements_of(constraints, constraint_count),
                    values::positive(tolerance));
            }
        })
        .transform([&](std::unique_ptr<ON_Geometry> edited) {
            std::ranges::for_each(complete, [whole](bool& out) { out = whole; });
            return edited;
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDGE_CHAINS]

extern "C" rhino_status rhino_edge_chain_read(
    const void* brep, const rhino_edge_link* chain, size_t count, double normalized, rhino_tangent_direction direction, rhino_edge_tangents* tangents) noexcept {
    return values::boundary(values::borrowed(tangents), [=] {
        return values::build_from([&](const ON_Brep& source, std::span<const rhino_edge_link> links) { return chain_tangents(source, links, normalized, direction); },
            values::as<ON_Brep>(brep),
            values::elements_of(chain, count));
    });
}

// --- [EDITS]

extern "C" rhino_status rhino_brep_edit_apply(const void* brep, const rhino_brep_edit* edit, void* _Nullable* _Nonnull result, bool* _Nullable complete) noexcept {
    std::ranges::for_each(values::borrowed(complete), [](bool& out) { out = false; });
    return values::boundary(
        values::borrowed(result),
        [brep, complete](const rhino_brep_edit& stated) {
            return values::build_from(
                [&](const ON_Brep& source) { return perform_edit(source, stated, values::borrowed(complete), [] static { return std::chrono::steady_clock::now(); }); }, values::as<ON_Brep>(brep));
        },
        values::borrowed(edit));
}

}
