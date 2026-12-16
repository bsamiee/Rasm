#include "rhino/modeling/breps.h"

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
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int bend_degree = 3;
constexpr int bend_refinements = 3;
constexpr unsigned int point_constraint = 27U;

constexpr values::Correspondence tangent_modes{
    values::Row{.encoded = rasm_rhino_tangent_direction_automatic, .decoded = CRhinoPolyEdge::tmAuto},
    values::Row{.encoded = rasm_rhino_tangent_direction_isocurve, .decoded = CRhinoPolyEdge::tmIsoDir},
    values::Row{.encoded = rasm_rhino_tangent_direction_perpendicular, .decoded = CRhinoPolyEdge::tmPerp}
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGE_CHAINS]

auto append_trim(CRhinoPolyEdge& polyedge, const ON_Brep& brep, rasm_rhino_edge_link link) -> std::expected<void, values::Rhino_error> {
    const auto* const trim = brep.Trim({ON_COMPONENT_INDEX::brep_trim, link.trim});
    return values::require(trim != nullptr && trim->Edge() != nullptr, values::Rhino_error::out_of_range).and_then([&] {
        auto segment = std::make_unique<CRhinoPolyEdgeSegment>();
        return values::require(segment->Create(trim) && (!link.reversed || segment->Reverse()) && polyedge.Append(segment.get()), values::Rhino_error::declined).transform([&] {
            const auto* const _ = segment.release();
        });
    });
}

auto sample_tangents(const CRhinoPolyEdge& polyedge, double normalized) -> std::expected<rasm_rhino_edge_tangents, values::Rhino_error> {
    const auto parameter = polyedge.Domain().ParameterAt(normalized);
    ON_3dPoint surface_point;
    std::array<ON_3dVector, 12> vectors{};
    auto& [tangent, binormal, isocurve, surface_tangent, normal, curvature, curvature_normal, du, dv, duu, duv, dvv] = vectors;
    const bool sampled = polyedge.EvaluateTangents(parameter, surface_point, tangent, binormal, isocurve, normal) && polyedge.EvSrfTangent(parameter, surface_point, surface_tangent, normal)
                         && polyedge.EvSrfNormalCurvature(parameter, surface_tangent, curvature, curvature_normal) && polyedge.EvSrfDerivatives(parameter, surface_point, du, dv, duu, duv, dvv);
    return values::require(sampled, values::Rhino_error::declined).transform([&] {
        const auto uv = polyedge.SurfaceParameter(parameter);
        const auto* const face = polyedge.FaceAt(parameter);
        const auto* const edge = polyedge.EdgeAt(parameter);
        return rasm_rhino_edge_tangents{
            .point = std::bit_cast<rasm_rhino_point>(surface_point),
            .tangent = std::bit_cast<rasm_rhino_vector>(tangent),
            .binormal = std::bit_cast<rasm_rhino_vector>(binormal),
            .isocurve = std::bit_cast<rasm_rhino_vector>(isocurve),
            .surface_tangent = std::bit_cast<rasm_rhino_vector>(surface_tangent),
            .normal = std::bit_cast<rasm_rhino_vector>(normal),
            .normal_curvature = std::bit_cast<rasm_rhino_vector>(curvature),
            .du = std::bit_cast<rasm_rhino_vector>(du),
            .dv = std::bit_cast<rasm_rhino_vector>(dv),
            .duu = std::bit_cast<rasm_rhino_vector>(duu),
            .duv = std::bit_cast<rasm_rhino_vector>(duv),
            .dvv = std::bit_cast<rasm_rhino_vector>(dvv),
            .uv = {.x = uv.x, .y = uv.y},
            .face = face == nullptr ? -1 : face->m_face_index,
            .edge = edge == nullptr ? -1 : edge->m_edge_index
        };
    });
}

auto chain_tangents(const ON_Brep& brep, std::span<const rasm_rhino_edge_link> chain, double normalized, rasm_rhino_tangent_direction direction)
    -> std::expected<rasm_rhino_edge_tangents, values::Rhino_error> {
    return values::require(!chain.empty() && ON_IsValid(normalized) && normalized >= 0.0 && normalized <= 1.0, values::Rhino_error::out_of_range)
        .and_then([&] { return tangent_modes.decode(direction); })
        .and_then([&](CRhinoPolyEdge::eTanMode mode) {
            CRhinoPolyEdge polyedge;
            polyedge.SetSrfTangentMode(mode);
            return values::each(chain, [&](rasm_rhino_edge_link link) { return append_trim(polyedge, brep, link); }).and_then([&] { return sample_tangents(polyedge, normalized); });
        });
}

// --- [STAGING]

template <std::predicate<ON_Brep&> Edit>
auto staged(const ON_Brep& source, Edit edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)},
        [&edit](ON_Brep& edited) {
            const bool changed = std::invoke(edit, edited) && edited.Compact();
            edited.SetTolerancesBoxesAndFlags();
            return changed;
        })
        .and_then([](std::unique_ptr<ON_Geometry> edited) { return values::require(edited->IsValid(), values::Rhino_error::invalid).transform([&] { return std::move(edited); }); });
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
    return values::traverse(edge.m_ti, from_trim).and_then([](const std::vector<double>& bounds) static {
        const auto bound = std::ranges::fold_left(bounds, 0.0, std::ranges::max);
        return values::require(ON_IsValid(bound), values::Rhino_error::failed).transform([bound] { return bound; });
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

auto side_of(const rasm_rhino_bend_constraint& row) -> std::expected<ON_Surface::ISO, values::Rhino_error> {
    constexpr std::array sides{ON_Surface::W_iso, ON_Surface::S_iso, ON_Surface::E_iso, ON_Surface::N_iso};
    const auto found = std::ranges::find(sides, row.trim_or_side, [](ON_Surface::ISO side) static { return static_cast<int>(side); });
    return found == sides.end() ? std::unexpected{values::Rhino_error::invalid} : std::expected<ON_Surface::ISO, values::Rhino_error>{*found};
}

auto trim_of(const ON_BrepFace& face, const rasm_rhino_bend_constraint& row) -> std::expected<std::reference_wrapper<const ON_BrepTrim>, values::Rhino_error> {
    const auto* const attached = face.Brep()->Trim({ON_COMPONENT_INDEX::brep_trim, row.trim_or_side});
    return values::present(attached != nullptr && attached->Face() == &face ? attached : nullptr, values::Rhino_error::out_of_range);
}

auto constraint_of(const ON_BrepFace& face, double tolerance, const rasm_rhino_bend_constraint& row) -> std::expected<ON_BendFaceConstraint, values::Rhino_error> {
    ON_BendFaceConstraint held;
    return values::visit_enumerator(row.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_trim_curve>) -> std::expected<bool, values::Rhino_error> {
                return values::build_from(
                    [&](const ON_BrepTrim& trim, const ON_Curve& curve) { return held.SetCurveConstraint(&trim, &curve, tolerance); }, trim_of(face, row), values::as<ON_Curve>(row.geometry));
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_trim_surface>) -> std::expected<bool, values::Rhino_error> {
                return values::build_from([&](const ON_BrepTrim& trim, const ON_Surface& surface) { return held.SetSurfaceConstraint(&trim, &surface, tolerance); },
                    trim_of(face, row),
                    values::as<ON_Surface>(row.geometry));
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_side_curve>) -> std::expected<bool, values::Rhino_error> {
                return values::build_from(
                    [&](ON_Surface::ISO side, const ON_Curve& curve) { return held.SetSurfaceSideConstraint(side, &curve, tolerance); }, side_of(row), values::as<ON_Curve>(row.geometry));
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_side_surface>) -> std::expected<bool, values::Rhino_error> {
                return values::build_from(
                    [&](ON_Surface::ISO side, const ON_Surface& surface) { return held.SetSurfaceSideConstraint(side, &surface, tolerance); }, side_of(row), values::as<ON_Surface>(row.geometry));
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_point>) -> std::expected<bool, values::Rhino_error> {
                return values::require(face.Domain(0).Includes(row.uv.x) && face.Domain(1).Includes(row.uv.y), values::Rhino_error::out_of_range)
                    .and_then([&] { return values::point_of(row.point); })
                    .transform([&](ON_3dPoint point) { return held.SetPointConstraint(row.uv.x, row.uv.y, point); });
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_singular_side>) -> std::expected<bool, values::Rhino_error> {
                return values::build_from([&](ON_Surface::ISO side, ON_3dPoint point) { return held.SetSingularConstraint(side, point); }, side_of(row), values::point_of(row.point));
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_closed_side>) -> std::expected<bool, values::Rhino_error> {
                return side_of(row).transform([&](ON_Surface::ISO side) { return held.SetClosedSurfaceConstraint(side); });
            },
            [&](magic_enum::enum_constant<rasm_rhino_bend_constraint_kind_seam>) -> std::expected<bool, values::Rhino_error> {
                return side_of(row).transform([&](ON_Surface::ISO side) { return held.SetSurfaceSeamFromEndsConstraint(side); });
            }
        })
        .and_then([](bool accepted) static { return values::require(accepted, values::Rhino_error::invalid); })
        .transform([&] { return held; });
}

auto pinned(const rasm_rhino_bend_constraint& row) -> bool { return row.kind == rasm_rhino_bend_constraint_kind_point; }

auto miss_of(const ON_Surface& surface, const ON_NurbsSurface& bent, const rasm_rhino_bend_constraint& row) -> ON_3dVector {
    ON_2dPoint at;
    const bool placed = surface.GetNurbFormParameterFromSurfaceParameter(row.uv.x, row.uv.y, &at.x, &at.y);
    return placed ? std::bit_cast<ON_3dPoint>(row.point) - bent.PointAt(at.x, at.y) : ON_3dVector::ZeroVector;
}

auto start_of(const ON_Surface& surface, std::span<const rasm_rhino_bend_constraint> rows) -> std::expected<ON_NurbsSurface, values::Rhino_error> {
    const auto knotted = [](ON_NurbsSurface& start, int direction, double at) static {
        return !start.Domain(direction).Includes(at, true)
               || std::ranges::contains(std::views::indices(start.KnotCount(direction)), at, [&start, direction](int index) { return start.Knot(direction, index); })
               || start.InsertKnot(direction, at, 1);
    };
    return values::filled(ON_NurbsSurface{}, values::Rhino_error::failed, [&](ON_NurbsSurface& start) {
        auto pins = rows | std::views::filter(pinned);
        return surface.GetNurbForm(start) > 0
               && (std::ranges::empty(pins)
                   || (start.IncreaseDegree(0, std::max(start.Degree(0), bend_degree)) && start.IncreaseDegree(1, std::max(start.Degree(1), bend_degree))))
               && std::ranges::all_of(pins, [&](const rasm_rhino_bend_constraint& row) {
                      ON_2dPoint at;
                      return surface.GetNurbFormParameterFromSurfaceParameter(row.uv.x, row.uv.y, &at.x, &at.y) && knotted(start, 0, at.x) && knotted(start, 1, at.y);
                  });
    });
}

auto bend_face(const ON_BrepFace& face, std::span<const rasm_rhino_bend_constraint> rows, double tolerance, double time_limit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    ON_Brep staged{*face.Brep()};
    auto& bent = staged.m_F[face.m_face_index];
    const auto claimed = [rows](const ON_BrepTrim& trim) {
        constexpr std::array by_trim{rasm_rhino_bend_constraint_kind_trim_curve, rasm_rhino_bend_constraint_kind_trim_surface};
        return std::ranges::any_of(rows, [&trim, &by_trim](const rasm_rhino_bend_constraint& row) {
            return !pinned(row) && row.trim_or_side == (std::ranges::contains(by_trim, row.kind) ? trim.m_trim_index : static_cast<int>(trim.m_iso));
        });
    };
    auto held = staged.m_T | std::views::filter([&](const ON_BrepTrim& trim) {
        return trim.Face() == &bent && (trim.m_type == ON_BrepTrim::boundary || trim.m_type == ON_BrepTrim::mated) && !claimed(trim);
    });
    ON_SimpleArray<ON_BendFaceConstraint> constraints;
    const auto append = [&constraints](const ON_BendFaceConstraint& constraint) { constraints.Append(constraint); };
    return values::require(!rows.empty() && ON_IsValid(time_limit) && time_limit >= 0.0, values::Rhino_error::out_of_range)
        .and_then([&] { return values::present(bent.SurfaceOf(), values::Rhino_error::invalid); })
        .and_then([&](const ON_Surface& surface) {
            return values::require(bent.ChangeSurface(staged.AddSurface(std::make_unique<Reparameterized_surface>(&surface).release())), values::Rhino_error::failed).and_then([&] {
                return start_of(surface, rows);
            });
        })
        .and_then([&](ON_NurbsSurface start) {
            const auto solved = [&] { return ON_BendBrepFace(bent, constraints, tolerance, time_limit, &start) == &start; };
            return values::each(rows, [&](const rasm_rhino_bend_constraint& row) { return constraint_of(bent, tolerance, row).transform(append); })
                .and_then([&] {
                    return values::each(held, [&](const ON_BrepTrim& trim) {
                        ON_BendFaceConstraint hold;
                        return values::require(hold.SetCurveConstraint(&trim, trim.Edge(), tolerance), values::Rhino_error::invalid).transform([&] { append(hold); });
                    });
                })
                .and_then([&] { return values::require(solved(), values::Rhino_error::declined); })
                .transform([&] {
                    auto pins = std::views::indices(constraints.Count()) | std::views::filter([&constraints](int at) { return constraints[at].m_contraint_type == point_constraint; });
                    const auto missed = [&](int at) { return miss_of(*bent.SurfaceOf(), start, rows[static_cast<std::size_t>(at)]); };
                    const bool _ = std::ranges::all_of(std::views::indices(bend_refinements), [&](int) {
                        const bool short_of = std::ranges::any_of(pins, [&](int at) { return missed(at).Length() > tolerance; });
                        std::ranges::for_each(pins, [&](int at) { constraints[at].m_point = constraints[at].m_point + missed(at); });
                        return short_of && solved();
                    });
                    return std::unique_ptr<ON_Geometry>{std::make_unique<ON_NurbsSurface>(std::move(start))};
                });
        });
}

// --- [EDITS]

auto perform_edit(const ON_Brep& brep, const rasm_rhino_brep_edit& edit, std::optional<bool&> complete) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    bool whole{true};
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_brep_edit_kind_collapse_edge>) {
                const auto& [edge, vertex, close_gap, _] = edit.data.collapse;
                return values::require(brep.Edge({ON_COMPONENT_INDEX::brep_edge, edge}) != nullptr && (vertex == -1 || brep.Vertex({ON_COMPONENT_INDEX::brep_vertex, vertex}) != nullptr),
                    values::Rhino_error::out_of_range)
                    .and_then([&] {
                        return staged(brep, [&](ON_Brep& edited) { return edited.CollapseEdge(edge, close_gap, vertex); });
                    });
            },
            [&](magic_enum::enum_constant<rasm_rhino_brep_edit_kind_disconnect_edge>) {
                return values::require(brep.Edge({ON_COMPONENT_INDEX::brep_edge, edit.data.edge}) != nullptr, values::Rhino_error::out_of_range).and_then([&] {
                    return staged(brep, [&](ON_Brep& edited) { return edited.DisconnectEdgeFaces(edit.data.edge); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_brep_edit_kind_unnest>) {
                const auto& unnest = edit.data.unnest;
                return values::enumerator_of(unnest.curves).and_then([&](rasm_rhino_unnest_curves curves) {
                    return staged(brep,
                        [&](ON_Brep& edited) { return edited.RemoveNesting(unnest.extract_single_segments, curves != rasm_rhino_unnest_curves_trims, curves != rasm_rhino_unnest_curves_edges); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_brep_edit_kind_combine>) {
                const auto& [vertex_marks, edge_marks, vertex_count, edge_count, tolerance] = edit.data.combine;
                return values::build_from(
                    [&](std::span<const std::int32_t> vertices, std::span<const std::int32_t> edges, double accuracy) { return combine_topology(brep, vertices, edges, accuracy, whole); },
                    values::elements_of(vertex_marks, vertex_count),
                    values::elements_of(edge_marks, edge_count),
                    values::positive(tolerance));
            },
            [&](magic_enum::enum_constant<rasm_rhino_brep_edit_kind_bend_face>) {
                const auto& [constraints, constraint_count, tolerance, seconds, face, _] = edit.data.bend;
                return values::build_from([&](const ON_BrepFace& bent, std::span<const rasm_rhino_bend_constraint> rows, double accuracy) { return bend_face(bent, rows, accuracy, seconds); },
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

extern "C" rasm_rhino_status rasm_rhino_edge_chain_read(
    const void* brep, const rasm_rhino_edge_link* chain, size_t count, double normalized, rasm_rhino_tangent_direction direction, rasm_rhino_edge_tangents* tangents) noexcept {
    return values::boundary(values::borrowed(tangents), [=] {
        return values::build_from([&](const ON_Brep& source, std::span<const rasm_rhino_edge_link> links) { return chain_tangents(source, links, normalized, direction); },
            values::as<ON_Brep>(brep),
            values::elements_of(chain, count));
    });
}

// --- [EDITS]

extern "C" rasm_rhino_status rasm_rhino_brep_edit_apply(const void* brep, const rasm_rhino_brep_edit* edit, void* _Nullable* _Nonnull result, bool* _Nullable complete) noexcept {
    std::ranges::for_each(values::borrowed(complete), [](bool& out) { out = false; });
    return values::boundary(
        values::borrowed(result),
        [brep, complete](const rasm_rhino_brep_edit& stated) {
            return values::build_from([&](const ON_Brep& source) { return perform_edit(source, stated, values::borrowed(complete)); }, values::as<ON_Brep>(brep));
        },
        values::borrowed(edit));
}

}
