#include "breps.h"

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkUnrollSrf.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"

#include "results.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::iterate;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto crossing_kinds = values::Correspondence{
    values::Row{.encoded = ON_SSX_EVENT::TYPE::transverse, .decoded = rhino_surface_crossing_kind_transverse},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::tangent, .decoded = rhino_surface_crossing_kind_tangent},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::overlap, .decoded = rhino_surface_crossing_kind_overlap},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::transverse_point, .decoded = rhino_surface_crossing_kind_transverse_point},
    values::Row{.encoded = ON_SSX_EVENT::TYPE::tangent_point, .decoded = rhino_surface_crossing_kind_tangent_point}
};

// --- [TYPES] ---------------------------------------------------------------------------

class Reparameterized_surface final : public ON_SurfaceProxy {
public:
    using ON_SurfaceProxy::ON_SurfaceProxy;

    auto GetNurbForm(ON_NurbsSurface& nurbs, double tolerance) const -> int override {
        const int form = ON_SurfaceProxy::GetNurbForm(nurbs, tolerance);
        return form == 1 ? 2 : form;
    }
};

struct Pin {
    int constraint;
    ON_2dPoint uv;
    ON_3dPoint target;
};

struct Bend_constraints {
    std::reference_wrapper<const ON_BrepFace> face;
    double tolerance;
    ON_SimpleArray<ON_BendFaceConstraint> items{};
    std::vector<Pin> pins{};
    std::set<int> trims{};
    std::set<ON_Surface::ISO> sides{};

    auto append(const rhino_bend_constraint& row) -> std::expected<void, values::Rhino_error> {
        ON_BendFaceConstraint item;
        const auto on_trim = [&](auto target, auto set) {
            const auto* const trim = face.get().Brep()->Trim(row.trim_or_side);
            return build_from(
                [&](const ON_BrepTrim& attached, const auto& geometry) {
                    return require(std::invoke(set, item, &attached, &geometry.get(), tolerance), values::Rhino_error::invalid).transform([&] { trims.insert(attached.m_trim_index); });
                },
                present(trim != nullptr && trim->Face() == &face.get() ? trim : nullptr, values::Rhino_error::out_of_range),
                std::move(target));
        };
        const auto on_side = [&](auto set, bool paired) {
            const auto side = magic_enum::enum_cast<ON_Surface::ISO>(row.trim_or_side);
            return require(side && *side >= ON_Surface::W_iso && *side <= ON_Surface::N_iso && set(*side), values::Rhino_error::invalid).transform([&] {
                constexpr std::array across_u{ON_Surface::W_iso, ON_Surface::E_iso};
                constexpr std::array across_v{ON_Surface::S_iso, ON_Surface::N_iso};
                const auto& pair = std::ranges::contains(across_u, *side) ? across_u : across_v;
                sides.insert_range(pair | std::views::filter([&](ON_Surface::ISO boundary) { return paired || boundary == *side; }));
            });
        };
        const auto match_side = [&](auto target) {
            return target.and_then([&](const auto& geometry) { return on_side([&](ON_Surface::ISO side) { return item.SetSurfaceSideConstraint(side, &geometry.get(), tolerance); }, false); });
        };
        return values::visit_enumerator(row.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_trim_curve>) { return on_trim(values::as<ON_Curve>(row.geometry), &ON_BendFaceConstraint::SetCurveConstraint); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_trim_surface>) { return on_trim(values::as<ON_Surface>(row.geometry), &ON_BendFaceConstraint::SetSurfaceConstraint); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_side_curve>) { return match_side(values::as<ON_Curve>(row.geometry)); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_side_surface>) { return match_side(values::as<ON_Surface>(row.geometry)); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_point>) {
                    const ON_2dPoint uv{row.uv.x, row.uv.y};
                    return require(face.get().Domain(0).Includes(uv.x) && face.get().Domain(1).Includes(uv.y), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::point_of(row.point); })
                        .and_then([&](ON_3dPoint target) {
                            return require(item.SetPointConstraint(uv.x, uv.y, target), values::Rhino_error::invalid).transform([&] {
                                pins.push_back({.constraint = items.Count(), .uv = uv, .target = target});
                            });
                        });
                },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_singular_side>) {
                    return values::point_of(row.point).and_then([&](ON_3dPoint point) { return on_side([&](ON_Surface::ISO side) { return item.SetSingularConstraint(side, point); }, false); });
                },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_closed_side>) { return on_side([&](ON_Surface::ISO side) { return item.SetClosedSurfaceConstraint(side); }, true); },
                [&](magic_enum::enum_constant<rhino_bend_constraint_kind_seam>) { return on_side([&](ON_Surface::ISO side) { return item.SetSurfaceSeamFromEndsConstraint(side); }, true); }
            })
            .transform([&] { items.Append(item); });
    }

    auto hold(const ON_BrepTrim& trim) -> std::expected<void, values::Rhino_error> {
        ON_BendFaceConstraint item;
        const auto* const edge = trim.Edge();
        return require(edge != nullptr && item.SetCurveConstraint(&trim, edge, tolerance), values::Rhino_error::invalid).transform([&] {
            item.m_rev_curve_constraint = trim.m_bRev3d ? 1U : 0U;
            items.Append(item);
        });
    }
};

template <typename Geometry>
struct Following_geometry {
    ON_SimpleArray<const Geometry*> items{};
    std::vector<int> indices{};

    auto non_empty() const [[clang::lifetimebound]] -> std::optional<const ON_SimpleArray<const Geometry*>&> {
        return items.Count() > 0 ? std::optional<const ON_SimpleArray<const Geometry*>&>{items} : std::nullopt;
    }

    auto append(const Geometry& geometry, int source) -> void {
        items.Append(&geometry);
        indices.push_back(source);
    }

    auto source_of(std::optional<const Geometry&> flattened) const -> int {
        return flattened.and_then([](const Geometry& held) static { return borrowed(CUD_source_index::Cast(held.GetUserData(ON_CLASS_ID(CUD_source_index)))); })
            .transform([this](const CUD_source_index& tag) { return tag.m_index >= 0 && std::cmp_less(tag.m_index, indices.size()) ? indices[static_cast<std::size_t>(tag.m_index)] : -1; })
            .value_or(-1);
    }
};

struct Unroll_marks {
    std::span<const ON_Geometry* const> inputs;
    Following_geometry<ON_Curve> curves{};
    Following_geometry<ON_TextDot> dots{};
    std::vector<std::unique_ptr<ON_TextDot>> point_markers{};

    auto is_point(int source) const -> bool { return ON_Point::Cast(inputs[static_cast<std::size_t>(source)]) != nullptr; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGE_CHAINS]

auto evaluate(const CRhinoPolyEdge& chain, double normalized) -> std::expected<rhino_edge_chain_sample, values::Rhino_error> {
    const auto parameter = chain.Domain().ParameterAt(normalized);
    ON_3dPoint point{ON_3dPoint::NanPoint};
    std::array<ON_3dVector, 11> vectors{};
    auto& [tangent, binormal, isocurve, surface_tangent, normal, curvature, du, dv, duu, duv, dvv] = vectors;
    return require(ON_Interval::ZeroToOne.Includes(normalized), values::Rhino_error::out_of_range)
        .and_then([&] {
            return require(chain.EvaluateTangents(parameter, point, tangent, binormal, isocurve, normal) && chain.EvSrfTangent(parameter, point, surface_tangent, normal)
                               && chain.EvSrfNormalCurvature(parameter, surface_tangent, curvature, normal) && chain.EvSrfDerivatives(parameter, point, du, dv, duu, duv, dvv),
                values::Rhino_error::declined);
        })
        .transform([&] {
            const auto uv = chain.SurfaceParameter(parameter);
            const auto face = borrowed(chain.FaceAt(parameter));
            const auto edge = borrowed(chain.EdgeAt(parameter));
            return rhino_edge_chain_sample{
                .point = std::bit_cast<rhino_point>(point),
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
                .face = face ? face->m_face_index : -1,
                .edge = edge ? edge->m_edge_index : -1
            };
        });
}

auto evaluate_chain(const ON_Brep& brep, std::span<const rhino_edge_chain_link> links, rhino_tangent_direction direction, std::span<const double> parameters, std::int32_t& refused)
    -> std::expected<std::vector<rhino_edge_chain_sample>, values::Rhino_error> {
    CRhinoPolyEdge chain;
    chain.SetSrfTangentMode(static_cast<CRhinoPolyEdge::eTanMode>(direction));
    const auto append = [&](rhino_edge_chain_link link) {
        const auto* const trim = brep.Trim(link.trim);
        return require(trim != nullptr && trim->Edge() != nullptr, values::Rhino_error::out_of_range).and_then([&] {
            auto segment = std::make_unique<CRhinoPolyEdgeSegment>();
            return require(segment->Create(trim) && (!link.reversed || segment->Reverse()) && chain.Append(segment.get()), values::Rhino_error::declined).transform([&] {
                static_cast<void>(segment.release());
            });
        });
    };
    return require(!links.empty() && std::in_range<int>(links.size()), values::Rhino_error::out_of_range).and_then([&] { return each(links, append, values::naming(refused)); }).and_then([&] {
        return traverse(parameters, std::bind_front(evaluate, std::cref(chain)), [&refused, first = links.size()](values::Rhino_error cause, std::size_t at) {
            return values::naming(refused)(cause, first + at);
        });
    });
}

}

extern "C" rhino_status rhino_edge_chain_evaluate(const ON_Geometry* brep,
    const rhino_edge_chain_link* _Nullable chain,
    size_t link_count,
    rhino_tangent_direction direction,
    const double* _Nullable parameters,
    size_t sample_count,
    rhino_rows samples,
    int32_t* refused) noexcept {
    return values::boundary(
        samples,
        [=](std::int32_t& named) {
            return build_from(std::bind_back(evaluate_chain, std::ref(named)),
                piece_of<ON_Brep>(brep),
                values::elements_of(chain, link_count),
                values::enumerator_of(direction),
                values::elements_of(parameters, sample_count));
        },
        values::cleared(refused, -1));
}

// --- [EDITS]

namespace {

auto edited(const ON_Brep& source, std::predicate<ON_Brep&> auto edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)}, [&edit](ON_Brep& staged) {
        return require(std::invoke(edit, staged) && staged.Compact(), values::Rhino_error::declined).and_then([&staged] {
            staged.SetTolerancesBoxesAndFlags();
            return require(staged.IsValid(), values::Rhino_error::invalid);
        });
    });
}

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    auto slots = components | std::views::transform(user);
    std::ranges::transform(marks, slots.begin(), [](std::int32_t value) static noexcept { return ON_U{.i = value}; });
}

auto combine(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance, bool& complete)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto join = [&](ON_Brep& staged) {
        mark(staged.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
        mark(staged.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
        complete = RhinoBrepCombineMarkedVerticesAndEdges(staged, tolerance, true);
        const auto unmeasured = [](const ON_BrepEdge& edge) static { return edge.TrimCount() > 1 && edge.m_tolerance < 0.0; };
        const auto measure = [&staged](ON_BrepEdge& edge) {
            std::vector<double> deviations(edge.m_ti.UnsignedCount());
            return require(ON_ValidateEdgeTrims(staged, edge.m_edge_index, nullptr, nullptr, nullptr, deviations.data()), values::Rhino_error::failed).transform([&] {
                edge.m_tolerance = std::ranges::max(deviations);
            });
        };
        return require(staged.m_V.Count() < brep.m_V.Count() || staged.m_E.Count() < brep.m_E.Count(), values::Rhino_error::declined)
            .and_then([&] { return each(staged.m_E | std::views::filter(unmeasured), measure); })
            .and_then([&] { return require(staged.IsValid(), values::Rhino_error::invalid); });
    };
    return require(vertex_marks.size() == brep.m_V.UnsignedCount() && edge_marks.size() == brep.m_E.UnsignedCount(), values::Rhino_error::mismatched)
        .and_then([&] { return require(brep.IsValid(), values::Rhino_error::invalid); })
        .and_then([&] { return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)}, join); });
}

auto perform_edit(const ON_Brep& brep, const rhino_brep_edit& edit, bool& complete) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::visit_enumerator(edit.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_collapse_edge>) {
                const auto& [edge, vertex, close_gap, _] = edit.data.collapse;
                return require(brep.Edge(edge) != nullptr && (vertex == -1 || brep.Vertex(vertex) != nullptr), values::Rhino_error::out_of_range).and_then([&] {
                    return edited(brep, [&](ON_Brep& staged) { return staged.CollapseEdge(edge, close_gap, vertex); });
                });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_disconnect_edge>) {
                return require(brep.Edge(edit.data.edge) != nullptr, values::Rhino_error::out_of_range).and_then([&] {
                    return edited(brep, [&](ON_Brep& staged) { return staged.DisconnectEdgeFaces(edit.data.edge); });
                });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_unnest>) {
                const auto& [stated, extract_single_segments, _] = edit.data.unnest;
                return values::enumerator_of(stated).and_then([&](rhino_unnest_curves curves) {
                    return edited(brep, [&](ON_Brep& staged) { return staged.RemoveNesting(extract_single_segments, curves != rhino_unnest_curves_trims, curves != rhino_unnest_curves_edges); });
                });
            },
            [&](magic_enum::enum_constant<rhino_brep_edit_kind_combine>) {
                const auto& [vertex_marks, edge_marks, vertex_count, edge_count, tolerance] = edit.data.combine;
                return build_from([&](std::span<const std::int32_t> vertices, std::span<const std::int32_t> edges, double accuracy) { return combine(brep, vertices, edges, accuracy, complete); },
                    values::elements_of(vertex_marks, vertex_count),
                    values::elements_of(edge_marks, edge_count),
                    values::positive(tolerance));
            }
        });
}

}

extern "C" rhino_status rhino_brep_edit_apply(const ON_Geometry* brep, const rhino_brep_edit* edit, ON_Geometry* _Nullable* _Nonnull result, bool* _Nullable complete) noexcept {
    const auto answered = values::cleared(complete);
    return values::boundary(
        borrowed(result),
        [=](const rhino_brep_edit& stated) {
            bool whole{true};
            return piece_of<ON_Brep>(brep).and_then([&](const ON_Brep& source) { return perform_edit(source, stated, whole); }).transform([&](std::unique_ptr<ON_Geometry> made) {
                std::ranges::for_each(answered, [whole](bool& out) { out = whole; });
                return made;
            });
        },
        borrowed(edit));
}

// --- [BENDS]

namespace {

auto boundary_trims(const ON_BrepFace& face) {
    const auto& brep = *face.Brep();
    const auto at = [&brep]<typename Component>(
                        Component* (ON_Brep::*find)(int) const) { return std::views::transform([&brep, find](int index) { return borrowed(std::invoke(find, brep, index)); }); };
    return face.m_li
           | at(&ON_Brep::Loop)
           | std::views::join
           | std::views::transform([](const ON_BrepLoop& loop) static -> const auto& { return loop.m_ti; })
           | std::views::join
           | at(&ON_Brep::Trim)
           | std::views::join
           | std::views::filter([](const ON_BrepTrim& trim) static { return trim.m_type == ON_BrepTrim::boundary || trim.m_type == ON_BrepTrim::mated; });
}

auto start_surface(const ON_Surface& surface, std::vector<Pin>& pins) -> std::expected<std::unique_ptr<ON_NurbsSurface>, values::Rhino_error> {
    auto start = std::make_unique<ON_NurbsSurface>();
    const auto add_knot = [&](int direction, double at) {
        return values::elements_of(start->Knot(direction), static_cast<std::size_t>(start->KnotCount(direction))).and_then([&](std::span<const double> knots) {
            return require(!start->Domain(direction).Includes(at, true) || std::ranges::binary_search(knots, at) || start->InsertKnot(direction, at, 1), values::Rhino_error::failed);
        });
    };
    const auto locate = [&](Pin& pin) {
        const auto uv = pin.uv;
        return require(surface.GetNurbFormParameterFromSurfaceParameter(uv.x, uv.y, &pin.uv.x, &pin.uv.y) && pin.uv.IsValid(), values::Rhino_error::failed)
            .and_then([&] { return add_knot(0, pin.uv.x); })
            .and_then([&] { return add_knot(1, pin.uv.y); });
    };
    return require(surface.GetNurbForm(*start) > 0 && (pins.empty() || (start->IncreaseDegree(0, std::max(start->Degree(0), 3)) && start->IncreaseDegree(1, std::max(start->Degree(1), 3)))),
        values::Rhino_error::failed)
        .and_then([&] { return each(pins, locate); })
        .transform([&] { return std::move(start); });
}

auto solve_bend(const ON_BrepFace& face, Bend_constraints& held, ON_NurbsSurface& bent, double time_limit, values::Cancellation& cancellation, std::invocable auto now)
    -> std::expected<void, values::Rhino_error> {
    const auto began = now();
    const auto correct = [&](const Pin& pin) -> std::expected<double, values::Rhino_error> {
        const auto miss = pin.target - bent.PointAt(pin.uv.x, pin.uv.y);
        return require(miss.IsValid(), values::Rhino_error::failed).transform([&] {
            auto& aim = held.items[pin.constraint].m_point;
            aim = aim + miss;
            return miss.Length();
        });
    };
    const auto step = [&](double previous) {
        const auto remaining = time_limit > 0.0 ? time_limit - std::chrono::duration<double>(now() - began).count() : 0.0;
        return require(!cancellation.requested() && (time_limit <= 0.0 || remaining > 0.0) && ON_BendBrepFace(face, held.items, held.tolerance, remaining, &bent) == &bent && bent.IsValid(),
            values::Rhino_error::declined)
            .and_then([&] { return traverse(held.pins, correct); })
            .and_then([&](const std::vector<double>& misses) {
                const auto widest = std::ranges::fold_left(misses, 0.0, std::ranges::max);
                return require(widest <= held.tolerance || widest + held.tolerance < previous, values::Rhino_error::declined).transform([&] {
                    return widest > held.tolerance ? std::optional{widest} : std::nullopt;
                });
            });
    };
    return iterate(ON_UNSET_POSITIVE_VALUE, step).transform([](double) static {});
}

auto bend_face(const ON_BrepFace& face, std::span<const rhino_bend_constraint> rows, double tolerance, const rhino_face_bend& limits, std::int32_t& refused, std::invocable auto now)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    values::Cancellation cancellation{limits.cancellation};
    ON_Brep staged{*face.Brep()};
    auto& bent = staged.m_F[face.m_face_index];
    const auto surface = borrowed(bent.SurfaceOf());
    Bend_constraints held{.face = bent, .tolerance = tolerance};
    auto boundary = boundary_trims(bent);
    const auto capacity = rows.size() + static_cast<std::size_t>(std::ranges::distance(boundary));
    const auto attach = [&] {
        auto proxy = std::make_unique<Reparameterized_surface>(&*surface);
        const int index = staged.AddSurface(proxy.get());
        return require(index >= 0, values::Rhino_error::out_of_memory).and_then([&] {
            static_cast<void>(proxy.release());
            return require(bent.ChangeSurface(index, false), values::Rhino_error::failed);
        });
    };
    const auto free = [&held](const ON_BrepTrim& trim) { return !held.trims.contains(trim.m_trim_index) && !held.sides.contains(trim.m_iso); };
    return require(!rows.empty() && ON_IsValid(limits.seconds) && limits.seconds >= 0.0 && std::in_range<int>(capacity), values::Rhino_error::out_of_range)
        .and_then([&] { return require(surface.has_value(), values::Rhino_error::invalid); })
        .and_then([&] { return require(held.items.Reserve(capacity) != nullptr, values::Rhino_error::out_of_memory); })
        .and_then(attach)
        .and_then([&] { return each(rows, std::bind_front(&Bend_constraints::append, std::ref(held)), values::naming(refused)); })
        .and_then([&] { return each(boundary | std::views::filter(free), std::bind_front(&Bend_constraints::hold, std::ref(held))); })
        .and_then([&] { return start_surface(*surface, held.pins); })
        .and_then([&](std::unique_ptr<ON_NurbsSurface> start) { return solve_bend(bent, held, *start, limits.seconds, cancellation, now).and_then([&] { return values::adopt(std::move(start)); }); });
}

}

extern "C" rhino_status rhino_brep_face_bend(const ON_Geometry* brep, const rhino_face_bend* bend, ON_Geometry* _Nullable* _Nonnull surface, int32_t* refused) noexcept {
    return values::boundary(
        borrowed(surface),
        [brep](const rhino_face_bend& stated, std::int32_t& named) {
            return build_from(
                [&](const ON_BrepFace& face, std::span<const rhino_bend_constraint> rows, double tolerance) { return bend_face(face, rows, tolerance, stated, named, std::chrono::steady_clock::now); },
                piece_of<ON_Brep>(brep).and_then([&stated](const ON_Brep& source) { return present(source.Face(stated.face), values::Rhino_error::out_of_range); }),
                values::elements_of(stated.constraints, stated.constraint_count),
                values::positive(stated.tolerance));
        },
        borrowed(bend),
        values::cleared(refused, -1));
}

// --- [LOFTS]

namespace {

auto loft_curve_of(const rhino_loft_section& section) -> std::expected<std::unique_ptr<const CRhinoLoftCurve>, values::Rhino_error> {
    return build_from(
        [&](const ON_Curve& curve,
            std::optional<std::reference_wrapper<ON_BrepTrim>> trim,
            std::optional<ON_Plane> plane) -> std::expected<std::unique_ptr<const CRhinoLoftCurve>, values::Rhino_error> {
            const auto seam = ON_IsValid(section.seam) ? std::optional{section.seam} : std::nullopt;
            return require(!seam || curve.Domain().Includes(*seam), values::Rhino_error::out_of_range)
                .and_then([&] { return require(!trim || trim->get().Edge() != nullptr, values::Rhino_error::mismatched); })
                .and_then([&] {
                    auto held = std::make_unique<CRhinoLoftCurve>();
                    held->m_curve = curve.DuplicateCurve();
                    return require(held->m_curve != nullptr, values::Rhino_error::out_of_memory).transform([&] -> std::unique_ptr<const CRhinoLoftCurve> {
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
        decode_optional(section.brep == nullptr ? std::nullopt : std::optional<const rhino_loft_section&>{section},
            [](const rhino_loft_section& held) static {
                return piece_of<ON_Brep>(held.brep).and_then([&held](const ON_Brep& brep) { return present(brep.Trim(held.trim), values::Rhino_error::out_of_range); });
            }),
        decode_optional(section.planar ? std::optional<const rhino_plane&>{section.plane} : std::nullopt, values::plane_of));
}

auto arguments_of(const rhino_loft& loft) -> std::expected<CArgsRhinoLoftEx, values::Rhino_error> {
    CArgsRhinoLoftEx arguments;
    const auto set_end = [&](const rhino_loft_end& end, auto condition, auto direction, auto match, auto use, auto point) {
        return build_from(
            [&](rhino_loft_condition decoded, rhino_tangent_direction tangent, std::optional<ON_3dPoint> through) {
                std::invoke(condition, arguments, static_cast<CArgsRhinoLoftEx::LoftEnds>(decoded));
                std::invoke(direction, arguments, static_cast<CArgsRhinoLoftEx::TangentDirection>(tangent));
                std::invoke(match, arguments, end.matches_tangent);
                std::invoke(use, arguments, through ? 1 : 0);
                std::ranges::for_each(through, [&](const ON_3dPoint& at) { std::invoke(point, arguments, at); });
            },
            values::enumerator_of(end.condition),
            values::enumerator_of(end.direction),
            decode_optional(end.has_point ? std::optional<const rhino_point&>{end.point} : std::nullopt, values::point_of));
    };
    return build_from(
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
        values::positive(loft.angle_tolerance_radians),
        values::enumerator_of(loft.kind),
        values::enumerator_of(loft.simplification),
        decode_optional(loft.simplification == rhino_loft_simplification_rebuild ? std::optional<const int&>{loft.rebuild_points} : std::nullopt,
            [](int count) static { return require(count >= 2, values::Rhino_error::out_of_range).transform([count] { return count; }); }),
        decode_optional(loft.simplification == rhino_loft_simplification_refit ? std::optional<const double&>{loft.refit_tolerance} : std::nullopt, values::positive))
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

auto make_loft(std::span<const rhino_loft_section> sections, CArgsRhinoLoftEx arguments, std::int32_t& refused, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    Geometry_output<ON_Geometry*> made;
    return require(sections.size() >= 2U, values::Rhino_error::out_of_range)
        .and_then([&] { return traverse(sections, loft_curve_of, values::naming(refused)); })
        .and_then([&](const std::vector<std::unique_ptr<const CRhinoLoftCurve>>& curves) {
            const bool start_edge = curves.front()->m_trim != nullptr;
            const bool end_edge = curves.back()->m_trim != nullptr;
            return require((start_edge || !arguments.MatchStartTangent()) && (end_edge || !arguments.MatchEndTangent()), values::Rhino_error::mismatched)
                .transform([&] {
                    arguments.SetAllowStartTangent(start_edge);
                    arguments.SetAllowEndTangent(end_edge);
                })
                .and_then([&] { return values::simple_array_of(curves, &std::unique_ptr<const CRhinoLoftCurve>::get); })
                .and_then(
                    [&](ON_SimpleArray<const CRhinoLoftCurve*> inputs) { return require(RhinoSdkLoftEx(arguments, inputs, made.items) && made.items.Count() > 0, values::Rhino_error::declined); });
        })
        .and_then([&] { return made.send(receiver); });
}

}

extern "C" rhino_status rhino_loft_create(const rhino_loft* loft, const rhino_loft_section* _Nullable sections, size_t count, rhino_rows breps, int32_t* refused) noexcept {
    return values::boundary(
        [sections, count](const rhino_rows& receiver, const rhino_loft& stated, std::int32_t& named) {
            return build_from(std::bind_back(make_loft, std::ref(named), std::cref(receiver)), values::elements_of(sections, count), arguments_of(stated));
        },
        values::receiver_of(breps),
        borrowed(loft),
        values::cleared(refused, -1));
}

// --- [BLENDS]

namespace {

auto blend(const ON_SimpleArray<const ON_Curve*>& boundaries, const rhino_multi_blend& options, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const ON_SimpleArray<const ON_Curve*> unconstrained;
    Geometry_output<ON_Curve*> loop;
    ON_SimpleArray<int> loop_continuities;
    Geometry_output<ON_Curve*> interior;
    Geometry_output<ON_NurbsSurface*> patches;
    ON_SimpleArray<const ON_Curve*> edges;
    ON_wString refusal;
    return require(boundaries.Count() >= 3 && ON_IsValidPositiveNumber(options.tolerance) && ON_IsValidPositiveNumber(options.angle_tolerance_radians) && options.spans > 0 && options.continuity >= 0
                       && options.continuity <= 2,
        values::Rhino_error::out_of_range)
        .and_then([&] { return values::simple_array_of(std::views::repeat(options.continuity, boundaries.UnsignedCount())); })
        .and_then([&](const ON_SimpleArray<int>& continuities) {
            return require(
                RhCreateVariationalInput(boundaries, continuities, unconstrained, options.tolerance, options.angle_tolerance_radians, loop.items, loop_continuities, interior.items, refusal),
                values::Rhino_error::declined);
        })
        .and_then([&] { return values::assign_range(edges, loop.items); })
        .and_then([&] {
            const auto make = [&](const auto&... center) {
                return require(RhinoMakeMultiBlend(edges, center..., options.tolerance, options.spans, options.continuity, patches.items), values::Rhino_error::declined);
            };
            const auto oriented = [&](auto generate) {
                const auto normal = std::bit_cast<ON_3dVector>(options.normal).UnitVector();
                return build_from(generate, values::point_of(options.center), require(normal.IsUnitVector(), values::Rhino_error::invalid).transform([&] { return normal; }));
            };
            return values::visit_enumerator(options.kind,
                Overloaded{
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_automatic>) { return make(); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_center>) { return values::point_of(options.center).and_then(make); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_center_and_normal>) { return oriented(make); },
                    [&](magic_enum::enum_constant<rhino_multi_blend_center_kind_refined>) {
                        return oriented([&](ON_3dPoint center, ON_3dVector normal) {
                            return require(RhinoMakeMultiBlend(edges,
                                               center,
                                               normal,
                                               options.tolerance,
                                               options.angle_tolerance_radians,
                                               options.curvature_relative_tolerance,
                                               options.curvature_zero_tolerance,
                                               options.spans,
                                               options.max_refinements,
                                               options.continuity,
                                               patches.items),
                                values::Rhino_error::declined);
                        });
                    }
                });
        })
        .and_then([&] {
            return require(
                patches.items.Count() > 0 && std::ranges::all_of(patches.items, [](const ON_NurbsSurface* patch) { return patch != nullptr && patch->IsValid(); }), values::Rhino_error::invalid);
        })
        .and_then([&] { return patches.send(receiver); });
}

}

extern "C" rhino_status rhino_multi_blend_create(const ON_Geometry* _Nonnull const* _Nullable boundaries, size_t count, const rhino_multi_blend* blend, rhino_rows surfaces) noexcept {
    return values::boundary(
        [boundaries, count](const rhino_rows& receiver, const rhino_multi_blend& options) {
            return values::elements_of(boundaries, count).and_then(pieces_of<ON_Curve>).and_then(std::bind_back(modeling::blend, std::cref(options), std::cref(receiver)));
        },
        values::receiver_of(surfaces),
        borrowed(blend));
}

// --- [FITS]

namespace {

auto with_surface(const ON_Geometry& piece, auto use) {
    const auto brep = borrowed(ON_Brep::Cast(&piece));
    const auto proxy = borrowed(ON_SurfaceProxy::Cast(&piece));
    return require(brep ? brep->IsValidGeometry() : piece.IsValid() && (!proxy || proxy->ON_SurfaceProxy::IsValid()), values::Rhino_error::invalid).and_then([&] {
        return values::visit_object<ON_Brep, ON_Surface>(piece, use, values::Rhino_error::mismatched);
    });
}

auto refit(const ON_Geometry& geometry, rhino_fit_kind kind, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto linearize = [&]<typename Geometry>(bool (*fit)(const Geometry&, double, Geometry&)) {
        return values::as<Geometry>(geometry).and_then(
            [&](const Geometry& source) { return values::modify(std::make_unique<Geometry>(), [&](Geometry& made) { return fit(source, tolerance, made); }); });
    };
    return values::visit_enumerator(kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_fit_kind_straighten>) {
                const auto straighten_brep = [&](const ON_Brep& source) {
                    return values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(source)}, [&](ON_Brep& staged) {
                        return require(RhinoStraightenBrep(staged, tolerance) > 0, values::Rhino_error::declined).transform([&staged] { staged.SetTolerancesBoxesAndFlags(false); });
                    });
                };
                const auto straighten_surface = [&](const ON_Surface& source) {
                    return values::modify(std::unique_ptr<ON_Surface>{source.DuplicateSurface()}, [&](ON_Surface& staged) { return RhinoMakeG1Surface(staged, tolerance); });
                };
                return with_surface(geometry, Overloaded{straighten_brep, straighten_surface});
            },
            [&](magic_enum::enum_constant<rhino_fit_kind_linearize>) { return linearize(RhinoMakePiecewiseLinearSurface); },
            [&](magic_enum::enum_constant<rhino_fit_kind_polyline>) { return linearize(RhinoMakePiecewiseLinearCurve); }
        });
}

}

extern "C" rhino_status rhino_fit_create(const ON_Geometry* geometry, rhino_fit_kind kind, double tolerance, ON_Geometry* _Nullable* _Nonnull fit) noexcept {
    return values::boundary(
        borrowed(fit), [=] { return build_from([&](const ON_Geometry& lent, double accuracy) { return refit(lent, kind, accuracy); }, piece_of<ON_Geometry>(geometry), values::positive(tolerance)); });
}

// --- [UNROLLING]

namespace {

auto flattened_in(CRhinoUnroll& unroller, const Unroll_marks& marks) -> values::Geometry_rows<rhino_unroll_result> {
    Geometry_output<ON_Brep*> faces;
    ON_ClassArray<ON_SimpleArray<ON_Curve*>> curves;
    ON_ClassArray<ON_SimpleArray<ON_3dPoint>> points;
    ON_ClassArray<ON_SimpleArray<ON_TextDot*>> dots;
    const auto discard = boost::scope::scope_exit{[&] {
        std::ranges::for_each(curves | std::views::join, std::default_delete<ON_Curve>{});
        std::ranges::for_each(dots | std::views::join, std::default_delete<ON_TextDot>{});
    }};
    unroller.CollectResults(faces.items, curves, points, dots);
    values::Geometry_rows<rhino_unroll_result> made;
    const auto results = std::views::zip(faces.items, curves, points, dots);
    std::ranges::for_each(std::views::indices(std::ranges::ssize(results)), [&](std::ptrdiff_t index) {
        auto [brep, along, at, labels] = results[index];
        const auto append = [&made, face = static_cast<int>(index)](std::unique_ptr<ON_Geometry> flattened, int source) {
            std::ranges::for_each(borrowed(flattened.get()), [&](ON_Geometry&) {
                made.geometry.push_back(std::move(flattened));
                made.rows.push_back({.face_index = face, .source_index = source});
            });
        };
        append(std::unique_ptr<ON_Geometry>{std::exchange(brep, nullptr)}, -1);
        std::ranges::for_each(along, [&](ON_Curve*& curve) {
            const int source = marks.curves.source_of(borrowed(curve));
            append(std::unique_ptr<ON_Geometry>{std::exchange(curve, nullptr)}, source);
        });
        std::ranges::for_each(at, [&append](const ON_3dPoint& point) { append(std::make_unique<ON_Point>(point), -1); });
        std::ranges::for_each(labels, [&](ON_TextDot*& label) {
            const int source = marks.dots.source_of(borrowed(label));
            std::unique_ptr<ON_TextDot> dot{std::exchange(label, nullptr)};
            append(source >= 0 && marks.is_point(source) ? std::unique_ptr<ON_Geometry>{std::make_unique<ON_Point>(dot->CenterPoint())} : std::move(dot), source);
        });
    });
    return made;
}

auto unroll_marks(std::span<const ON_Geometry* const> marked, std::int32_t& refused) -> std::expected<Unroll_marks, values::Rhino_error> {
    Unroll_marks marks{.inputs = marked};
    const auto append = [&](int source) {
        return present(marked[static_cast<std::size_t>(source)], values::Rhino_error::invalid).and_then([&](const ON_Geometry& geometry) {
            return values::visit_object<ON_Curve, ON_TextDot, ON_Point>(geometry,
                Overloaded{
                    [&](const ON_Curve& curve) -> std::expected<void, values::Rhino_error> {
                        marks.curves.append(curve, source);
                        return {};
                    },
                    [&](const ON_TextDot& dot) -> std::expected<void, values::Rhino_error> {
                        marks.dots.append(dot, source);
                        return {};
                    },
                    [&](const ON_Point& point) {
                        return values::check(point.point).transform([&](const ON_3dPoint& at) {
                            auto marker = std::make_unique<ON_TextDot>(at, L"•", nullptr);
                            marks.dots.append(*marker, source);
                            marks.point_markers.push_back(std::move(marker));
                        });
                    }
                },
                values::Rhino_error::mismatched);
        });
    };
    return values::bounded_count<int>(marked.size()).and_then([&](int count) { return each(std::views::indices(count), append, values::naming(refused)); }).transform([&] { return std::move(marks); });
}

auto unroll(const ON_Geometry& source, double absolute, double relative, const Unroll_marks& marks) -> std::expected<values::Geometry_rows<rhino_unroll_result>, values::Rhino_error> {
    const auto flatten = [&](const auto& shape) {
        CRhinoUnroll unroller{&shape, absolute, relative};
        return require(unroller.PrepareFaces() == 0, values::Rhino_error::declined)
            .and_then([&] {
                std::ranges::for_each(marks.dots.non_empty(), [&unroller](const ON_SimpleArray<const ON_TextDot*>& dots) { unroller.PrepareDots(dots); });
                std::ranges::for_each(marks.curves.non_empty(), [&unroller](const ON_SimpleArray<const ON_Curve*>& curves) { unroller.PrepareCurves(curves); });
                return require(unroller.FlattenFaces() && unroller.CreateFlatBreps(false, 0.0) > 0, values::Rhino_error::declined);
            })
            .and_then([&] {
                auto flattened = flattened_in(unroller, marks);
                return require(!flattened.geometry.empty(), values::Rhino_error::failed).transform([&flattened] { return std::move(flattened); });
            });
    };
    return with_surface(source, flatten);
}

}

extern "C" rhino_status rhino_unroll_create(const ON_Geometry* source,
    const ON_Geometry* _Nonnull const* _Nullable marks,
    size_t mark_count,
    double absolute_tolerance,
    double relative_tolerance,
    rhino_rows results,
    int32_t* refused) noexcept {
    return values::boundary(
        results,
        [=](std::int32_t& named) {
            return build_from(
                [&](const ON_Geometry& geometry, double absolute, double relative, std::span<const ON_Geometry* const> following) {
                    return unroll_marks(following, named).and_then([&](const Unroll_marks& prepared) { return unroll(geometry, absolute, relative, prepared); });
                },
                piece_of<ON_Geometry>(source),
                values::positive(absolute_tolerance),
                values::positive(relative_tolerance),
                values::elements_of(marks, mark_count));
        },
        values::cleared(refused, -1));
}

// --- [CROSSINGS]

namespace {

auto crossing_of(ON_SSX_EVENT& event, std::vector<std::unique_ptr<ON_Curve>>& curves) -> rhino_surface_crossing {
    const bool curved = event.IsCurveEvent() || event.IsOverlapEvent();
    const auto harvest = [&](ON_Curve*& slot) {
        const auto take = [&] {
            curves.push_back(std::unique_ptr<ON_Curve>{std::exchange(slot, nullptr)});
            return static_cast<std::int32_t>(curves.size() - 1UZ);
        };
        return curved && slot != nullptr ? take() : -1;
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

auto intersection(const ON_Surface& first, const ON_Surface& second, const rhino_surface_intersection& options, const rhino_rows& receiver, const rhino_rows& curves)
    -> std::expected<void, values::Rhino_error> {
    return require(ON_IsValidPositiveNumber(options.tolerance) && ON_IsValid(options.overlap_tolerance) && ON_IsValid(options.fitting_tolerance)
                       && (options.overlap_tolerance == 0.0 || options.overlap_tolerance >= options.tolerance) && options.fitting_tolerance >= 0.0,
        values::Rhino_error::invalid)
        .and_then([&] {
            ON_ClassArray<ON_SSX_EVENT> crossings;
            const auto count = first.IntersectSurface(&second, crossings, options.tolerance, options.overlap_tolerance, options.fitting_tolerance);
            return require(count == crossings.Count(), values::Rhino_error::failed).and_then([&] {
                std::vector<std::unique_ptr<ON_Curve>> harvested;
                std::vector<rhino_surface_crossing> rows;
                rows.reserve(crossings.UnsignedCount());
                std::ranges::for_each(crossings, [&](ON_SSX_EVENT& event) { rows.push_back(crossing_of(event, harvested)); });
                return values::answer(receiver, rows).and_then([&] { return values::answer(curves, std::move(harvested)); });
            });
        });
}

}

extern "C" rhino_status rhino_surface_crossings_read(const ON_Geometry* first, const ON_Geometry* second, const rhino_surface_intersection* options, rhino_rows crossings, rhino_rows curves) noexcept {
    return values::boundary(
        [&](const rhino_surface_intersection& configuration, const rhino_rows& receiver) {
            return build_from([&](const ON_Surface& source, const ON_Surface& target) { return intersection(source, target, configuration, receiver, curves); },
                values::as<ON_Surface>(first),
                values::as<ON_Surface>(second));
        },
        borrowed(options),
        values::receiver_of(crossings));
}

}
