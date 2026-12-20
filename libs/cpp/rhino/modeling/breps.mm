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
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/modeling/traversals.hpp"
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

auto edge_tangents(const CRhinoPolyEdge& polyedge, double parameter) -> std::expected<rhino_edge_tangents, values::Rhino_error> {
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

auto sample_tangents(const CRhinoPolyEdge& polyedge, double normalized) -> std::expected<rhino_edge_tangents, values::Rhino_error> {
    return values::require(ON_Interval::ZeroToOne.Includes(normalized), values::Rhino_error::out_of_range).and_then([&] { return edge_tangents(polyedge, polyedge.Domain().ParameterAt(normalized)); });
}

template <std::invocable<const CRhinoPolyEdge&> Sample>
auto with_chain(const ON_Brep& brep, std::span<const rhino_edge_link> chain, rhino_tangent_direction direction, Sample sample) -> std::invoke_result_t<Sample&, const CRhinoPolyEdge&> {
    return values::require(!chain.empty() && std::in_range<int>(chain.size()), values::Rhino_error::out_of_range)
        .and_then([&] { return values::enumerator_of(direction); })
        .and_then([&](rhino_tangent_direction mode) {
            CRhinoPolyEdge polyedge;
            polyedge.SetSrfTangentMode(static_cast<CRhinoPolyEdge::eTanMode>(mode));
            const auto append = [&](rhino_edge_link link) {
                const auto* const trim = brep.Trim(link.trim);
                return values::require(trim != nullptr && trim->Edge() != nullptr, values::Rhino_error::out_of_range).and_then([&] {
                    auto segment = std::make_unique<CRhinoPolyEdgeSegment>();
                    return values::require(segment->Create(trim) && (!link.reversed || segment->Reverse()) && polyedge.Append(segment.get()), values::Rhino_error::declined).transform([&] {
                        static_cast<void>(segment.release());
                    });
                });
            };
            return values::each(chain, append).and_then([&] { return std::invoke(sample, std::as_const(polyedge)); });
        });
}

// --- [STAGING]

template <std::predicate<ON_Brep&> Edit>
auto staged(const ON_Brep& source, Edit edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)}, [&edit](ON_Brep& edited) {
        return values::require(std::invoke(edit, edited) && edited.Compact(), values::Rhino_error::declined).and_then([&] {
            edited.SetTolerancesBoxesAndFlags();
            return values::require(edited.IsValid(), values::Rhino_error::invalid);
        });
    });
}

// --- [COMBINATION]

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    auto slots = components | std::views::transform(user);
    std::ranges::transform(marks, slots.begin(), [](std::int32_t value) static noexcept { return ON_U{.i = value}; });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance, bool& whole)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto combine = [&](ON_Brep& combined) {
        mark(combined.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
        mark(combined.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
        whole = RhinoBrepCombineMarkedVerticesAndEdges(combined, tolerance, true);
        const auto unresolved = [](const ON_BrepEdge& edge) static { return edge.TrimCount() > 1 && edge.m_tolerance < 0.0; };
        const auto measure = [&](ON_BrepEdge& edge) {
            std::vector<double> deviations(edge.m_ti.UnsignedCount());
            return values::require(ON_ValidateEdgeTrims(combined, edge.m_edge_index, nullptr, nullptr, nullptr, deviations.data()), values::Rhino_error::failed).transform([&] {
                edge.m_tolerance = std::ranges::max(deviations);
            });
        };
        return values::require(combined.m_V.Count() < brep.m_V.Count() || combined.m_E.Count() < brep.m_E.Count(), values::Rhino_error::declined)
            .and_then([&] { return values::each(combined.m_E | std::views::filter(unresolved), measure); })
            .and_then([&] { return values::require(combined.IsValid(), values::Rhino_error::invalid); });
    };
    return values::require(vertex_marks.size() == brep.m_V.UnsignedCount() && edge_marks.size() == brep.m_E.UnsignedCount(), values::Rhino_error::mismatched)
        .and_then([&] { return values::require(brep.IsValid(), values::Rhino_error::invalid); })
        .and_then([&] { return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)}, combine); });
}

// --- [BENDING]

auto bend_face(const ON_BrepFace& face, std::span<const rhino_bend_constraint> rows, double tolerance, double time_limit, std::invocable auto now)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    ON_Brep staged{*face.Brep()};
    auto& bent = staged.m_F[face.m_face_index];
    const auto surface = values::borrowed(bent.SurfaceOf());
    const auto attach = [&] {
        auto proxy = std::make_unique<Reparameterized_surface>(&*surface);
        const int index = staged.AddSurface(proxy.get());
        return values::require(index >= 0, values::Rhino_error::out_of_memory).and_then([&] {
            static_cast<void>(proxy.release());
            return values::require(bent.ChangeSurface(index, false), values::Rhino_error::failed);
        });
    };

    ON_SimpleArray<ON_BendFaceConstraint> constraints;
    std::vector<int> pins;
    std::set<int> trims;
    std::set<ON_Surface::ISO> sides;
    const auto append = [&](const rhino_bend_constraint& row) {
        ON_BendFaceConstraint held;
        const auto on_trim = [&](auto target, auto set) {
            const auto* const trim = staged.Trim(row.trim_or_side);
            return values::build_from(
                [&](const ON_BrepTrim& attached, const auto& geometry) {
                    return values::require(std::invoke(set, held, &attached, &geometry.get(), tolerance), values::Rhino_error::invalid).transform([&] { trims.insert(attached.m_trim_index); });
                },
                values::present(trim != nullptr && trim->Face() == &bent ? trim : nullptr, values::Rhino_error::out_of_range),
                std::move(target));
        };
        const auto on_side = [&](auto set, bool paired = false) {
            const auto side = magic_enum::enum_cast<ON_Surface::ISO>(row.trim_or_side);
            return values::require(side && *side >= ON_Surface::W_iso && *side <= ON_Surface::N_iso && set(*side), values::Rhino_error::invalid).transform([&] {
                constexpr std::array horizontal{ON_Surface::W_iso, ON_Surface::E_iso};
                constexpr std::array vertical{ON_Surface::S_iso, ON_Surface::N_iso};
                const auto& pair = std::ranges::contains(horizontal, *side) ? horizontal : vertical;
                sides.insert_range(pair | std::views::filter([&](ON_Surface::ISO boundary) { return paired || boundary == *side; }));
            });
        };
        const auto match = [&](auto target) {
            return target.and_then([&](const auto& geometry) { return on_side([&](ON_Surface::ISO side) { return held.SetSurfaceSideConstraint(side, &geometry.get(), tolerance); }); });
        };
        return values::visit_enumerator(row.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_trim_curve>) { return on_trim(values::as<ON_Curve>(row.geometry), &ON_BendFaceConstraint::SetCurveConstraint); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_trim_surface>) { return on_trim(values::as<ON_Surface>(row.geometry), &ON_BendFaceConstraint::SetSurfaceConstraint); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_side_curve>) { return match(values::as<ON_Curve>(row.geometry)); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_side_surface>) { return match(values::as<ON_Surface>(row.geometry)); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_point>) {
                    return values::require(bent.Domain(0).Includes(row.uv.x) && bent.Domain(1).Includes(row.uv.y), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::point_of(row.point); })
                        .and_then([&](ON_3dPoint point) { return values::require(held.SetPointConstraint(row.uv.x, row.uv.y, point), values::Rhino_error::invalid); })
                        .transform([&] { pins.push_back(constraints.Count()); });
                },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_singular_side>) {
                    return values::point_of(row.point).and_then([&](ON_3dPoint point) { return on_side([&](ON_Surface::ISO side) { return held.SetSingularConstraint(side, point); }); });
                },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_closed_side>) { return on_side([&](ON_Surface::ISO side) { return held.SetClosedSurfaceConstraint(side); }, true); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_seam>) { return on_side([&](ON_Surface::ISO side) { return held.SetSurfaceSeamFromEndsConstraint(side); }, true); }
            })
            .transform([&] { constraints.Append(held); });
    };
    auto face_trims = bent.m_li | std::views::transform([&](int index) { return values::borrowed(staged.Loop(index)); }) | std::views::join
                    | std::views::transform([](const ON_BrepLoop& loop) static -> const ON_SimpleArray<int>& { return loop.m_ti; }) | std::views::join
                    | std::views::transform([&](int index) { return values::borrowed(staged.Trim(index)); }) | std::views::join;
    const auto hold_boundary = [&] {
        const auto boundary = [&](const ON_BrepTrim& trim) {
            return (trim.m_type == ON_BrepTrim::boundary || trim.m_type == ON_BrepTrim::mated) && !trims.contains(trim.m_trim_index) && !sides.contains(trim.m_iso);
        };
        return values::each(face_trims | std::views::filter(boundary), [&](const ON_BrepTrim& trim) {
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
    const auto knot = [&](int direction, double at) {
        return values::elements_of(start->Knot(direction), static_cast<std::size_t>(start->KnotCount(direction))).and_then([&](std::span<const double> knots) {
            return values::require(!start->Domain(direction).Includes(at, true) || std::ranges::binary_search(knots, at) || start->InsertKnot(direction, at, 1), values::Rhino_error::failed);
        });
    };
    const auto locate = [&](int index) {
        const auto& uv = rows[static_cast<std::size_t>(index)].uv;
        return values::filled(ON_2dPoint::NanPoint, values::Rhino_error::failed, [&](ON_2dPoint& at) {
            return surface->GetNurbFormParameterFromSurfaceParameter(uv.x, uv.y, &at.x, &at.y) && at.IsValid();
        }).and_then([&](ON_2dPoint at) { return knot(0, at.x).and_then([&] { return knot(1, at.y); }).transform([at] { return at; }); });
    };
    const auto solve = [&](const std::vector<ON_2dPoint>& parameters) -> std::expected<void, values::Rhino_error> {
        const auto began = now();
        const auto correct = [&](const auto& pin) {
            const auto& [index, uv] = pin;
            const auto miss = std::bit_cast<ON_3dPoint>(rows[static_cast<std::size_t>(index)].point) - start->PointAt(uv.x, uv.y);
            return values::require(miss.IsValid(), values::Rhino_error::failed).transform([&] {
                auto& target = constraints[index].m_point;
                target = target + miss;
                return miss.Length();
            });
        };
        const auto step = [&](double previous) {
            const auto remaining = time_limit > 0.0 ? time_limit - std::chrono::duration<double>(now() - began).count() : 0.0;
            return values::require(
                (time_limit <= 0.0 || remaining > 0.0) && ON_BendBrepFace(bent, constraints, tolerance, remaining, start.get()) == start.get() && start->IsValid(), values::Rhino_error::declined)
                .and_then([&] {
                    double maximum{};
                    return values::each(std::views::zip(pins, parameters), [&](const auto& pin) {
                        return correct(pin).transform([&](double distance) { maximum = std::max(maximum, distance); });
                    }).and_then([&] {
                        return values::require(maximum <= tolerance || maximum + tolerance < previous, values::Rhino_error::declined).transform([&] {
                            return maximum > tolerance ? std::optional{maximum} : std::nullopt;
                        });
                    });
                });
        };
        return converge(step(ON_UNSET_POSITIVE_VALUE), step);
    };

    const auto boundary_count = static_cast<std::size_t>(std::ranges::distance(face_trims));
    return values::require(
        !rows.empty() && ON_IsValid(time_limit) && time_limit >= 0.0 && rows.size() <= static_cast<std::size_t>(std::numeric_limits<int>::max()) - boundary_count, values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(surface.has_value(), values::Rhino_error::invalid); })
        .and_then([&] { return values::require(start != nullptr && constraints.Reserve(rows.size() + boundary_count) != nullptr, values::Rhino_error::out_of_memory); })
        .and_then(attach)
        .and_then([&] { return values::each(rows, append); })
        .and_then(hold_boundary)
        .and_then(prepare)
        .and_then([&] { return values::traverse(pins, locate); })
        .and_then(solve)
        .and_then([&] { return values::adopt(std::move(start)); });
}

// --- [EDITS]

auto perform_edit(const ON_Brep& brep, const rhino_brep_edit& edit, std::optional<bool&> complete, std::invocable auto now) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    bool whole{true};
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_collapse_edge>) {
                const auto& [edge, vertex, close_gap, _] = edit.data.collapse;
                return values::require(brep.Edge(edge) != nullptr && (vertex == -1 || brep.Vertex(vertex) != nullptr), values::Rhino_error::out_of_range).and_then([&] {
                    return staged(brep, [&](ON_Brep& edited) { return edited.CollapseEdge(edge, close_gap, vertex); });
                });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_disconnect_edge>) {
                return values::require(brep.Edge(edit.data.edge) != nullptr, values::Rhino_error::out_of_range).and_then([&] {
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
                    values::present(brep.Face(face), values::Rhino_error::out_of_range),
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
        return values::build_from([&](const ON_Brep& source, std::span<const rhino_edge_link> links) { return with_chain(source, links, direction, std::bind_back(sample_tangents, normalized)); },
            values::as<ON_Brep>(brep),
            values::elements_of(chain, count));
    });
}

extern "C" rhino_status rhino_edge_chain_sample(const void* brep,
    const rhino_edge_link* _Nullable chain,
    size_t link_count,
    rhino_tangent_direction direction,
    const double* _Nullable parameters,
    size_t sample_count,
    rhino_rows tangents) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from(
                [&](const ON_Brep& source, std::span<const rhino_edge_link> links, std::span<const double> positions) {
                    return with_chain(source, links, direction, [&](const CRhinoPolyEdge& edge) {
                        return values::traverse(positions, std::bind_front(sample_tangents, std::cref(edge))).transform([&](const auto& samples) { values::deliver(receiver, samples); });
                    });
                },
                values::as<ON_Brep>(brep),
                values::elements_of(chain, link_count),
                values::elements_of(parameters, sample_count));
        },
        values::receiver_of(tangents));
}

// --- [EDITS]

extern "C" rhino_status rhino_brep_edit_apply(const void* brep, const rhino_brep_edit* edit, void* _Nullable* _Nonnull result, bool* _Nullable complete) noexcept {
    std::ranges::for_each(values::borrowed(complete), [](bool& out) { out = false; });
    return values::boundary(
        values::borrowed(result),
        [brep, complete](const rhino_brep_edit& stated) {
            return values::as<ON_Brep>(brep).and_then([&](const ON_Brep& source) { return perform_edit(source, stated, values::borrowed(complete), std::chrono::steady_clock::now); });
        },
        values::borrowed(edit));
}

}
