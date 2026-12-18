#include "rhino/modeling/subds.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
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
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto symmetry_kinds = values::Correspondence{
    values::Row{.encoded = rhino_subd_symmetry_kind_reflect, .decoded = ON_Symmetry::Type::Reflect},
    values::Row{.encoded = rhino_subd_symmetry_kind_rotate, .decoded = ON_Symmetry::Type::Rotate},
    values::Row{.encoded = rhino_subd_symmetry_kind_reflect_and_rotate, .decoded = ON_Symmetry::Type::ReflectAndRotate}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Edit_report {
    std::vector<rhino_subd_change> changes{};
    rhino_subd_correspondence_kind correspondence{rhino_subd_correspondence_kind_exact};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SERIALIZATION]

auto subd_lock_for(const ON_SubD& subd) noexcept -> std::mutex& {
    constexpr std::size_t stripes = 64UZ;
    [[clang::no_destroy]] static std::array<std::mutex, stripes> locks{};
    const auto address = std::bit_cast<std::uintptr_t>(&subd);
    return locks[((address >> 4U) ^ (address >> 16U)) % stripes];
}

// --- [COMPONENTS]

auto component_record(const ON_COMPONENT_INDEX& index) noexcept -> rhino_component_index { return std::bit_cast<rhino_component_index>(index); }

auto component_key(const ON_COMPONENT_INDEX& index) noexcept -> std::uint64_t { return std::bit_cast<std::uint64_t>(index); }

auto visit_components(const ON_SubD& subd, std::invocable<ON_SubDComponentPtr> auto step) -> void {
    const auto total = std::size_t{subd.VertexCount()} + subd.EdgeCount() + subd.FaceCount();
    ON_SubDComponentIterator cursor{subd};
    cursor.FirstComponent();
    std::ranges::for_each(std::views::indices(total), [&](auto) { std::invoke(step, ++cursor); });
}

auto snapshot_components(const ON_SubD& subd) -> ankerl::unordered_dense::set<std::uint64_t> {
    ankerl::unordered_dense::set<std::uint64_t> ids;
    ids.reserve(std::size_t{subd.VertexCount()} + subd.EdgeCount() + subd.FaceCount());
    visit_components(subd, [&](ON_SubDComponentPtr component) { ids.emplace(component_key(component.ComponentIndex())); });
    return ids;
}

auto unknown_added(const ON_SubD& subd, const ankerl::unordered_dense::set<std::uint64_t>& existing) -> Edit_report {
    Edit_report report{.correspondence = rhino_subd_correspondence_kind_unknown};
    visit_components(subd, [&](ON_SubDComponentPtr component) {
        const auto id = component.ComponentIndex();
        if (!existing.contains(component_key(id))) {
            report.changes.push_back({.source = {}, .target = component_record(id), .added = true, .paired = false, .reserved = {}});
        }
    });
    return report;
}

auto symmetry_report(const ON_SubD& subd, const ankerl::unordered_dense::set<std::uint64_t>& existing) -> Edit_report {
    Edit_report report{};
    std::size_t paired{};
    ON_SimpleArray<ON_SubDComponentPtr> set;
    visit_components(subd, [&](ON_SubDComponentPtr component) {
        const auto id = component.ComponentIndex();
        if (existing.contains(component_key(id))) {
            return;
        }
        set.SetCount(0);
        const bool matched = subd.GetSymmetrySet(component, true, set) >= 2U && set[0].IsNotNull() && set[0].ComponentIndex() != id && existing.contains(component_key(set[0].ComponentIndex()));
        paired += matched ? 1UZ : 0UZ;
        report.changes.push_back({
            .source = matched ? component_record(set[0].ComponentIndex()) : rhino_component_index{},
            .target = component_record(id),
            .added = true,
            .paired = matched,
            .reserved = {}
        });
    });
    report.correspondence = report.changes.empty() || paired == report.changes.size() ? rhino_subd_correspondence_kind_exact
                            : paired > 0U                                             ? rhino_subd_correspondence_kind_partial
                                                                                      : rhino_subd_correspondence_kind_unknown;
    return report;
}

auto patch_report(const ON_SimpleArray<ON_SubDEdgePtr>& boundary,
    const ankerl::unordered_dense::set<unsigned>& boundary_edges,
    const ankerl::unordered_dense::set<unsigned>& boundary_vertices) -> Edit_report {
    Edit_report report{};
    ankerl::unordered_dense::set<unsigned> seen_faces;
    ankerl::unordered_dense::set<unsigned> seen_edges;
    ankerl::unordered_dense::set<unsigned> seen_vertices;
    std::vector<const ON_SubDFace*> frontier;
    const auto enqueue_face = [&](const ON_SubDFace* face) {
        if (face != nullptr && face->Mark() && seen_faces.emplace(face->m_id).second) {
            frontier.push_back(face);
        }
    };
    std::ranges::for_each(boundary, [&](ON_SubDEdgePtr edge_ptr) {
        if (const auto* const edge = edge_ptr.Edge(); edge != nullptr) {
            const auto source = component_record(edge->ComponentIndex());
            std::ranges::for_each(std::views::indices(edge->FaceCount()), [&](unsigned index) {
                if (const auto* const face = edge->Face(index); face != nullptr && face->Mark()) {
                    const bool first_seen = seen_faces.emplace(face->m_id).second;
                    if (first_seen) {
                        frontier.push_back(face);
                    }
                    report.changes.push_back({.source = source, .target = component_record(face->ComponentIndex()), .added = first_seen, .paired = true, .reserved = {}});
                }
            });
        }
    });
    for (std::size_t cursor{}; cursor < frontier.size(); ++cursor) {
        const auto* const face = frontier[cursor];
        std::ranges::for_each(std::views::indices(face->EdgeCount()), [&](unsigned index) {
            if (const auto* const edge = face->Edge(index); edge != nullptr) {
                if (!boundary_edges.contains(edge->m_id) && seen_edges.emplace(edge->m_id).second) {
                    report.changes.push_back({.source = {}, .target = component_record(edge->ComponentIndex()), .added = true, .paired = false, .reserved = {}});
                }
                std::ranges::for_each(std::views::indices(edge->FaceCount()), [&](unsigned side) { enqueue_face(edge->Face(side)); });
            }
            if (const auto* const vertex = face->Vertex(index); vertex != nullptr && !boundary_vertices.contains(vertex->m_id) && seen_vertices.emplace(vertex->m_id).second) {
                report.changes.push_back({.source = {}, .target = component_record(vertex->ComponentIndex()), .added = true, .paired = false, .reserved = {}});
            }
        });
    }
    std::ranges::for_each(frontier, [&](const ON_SubDFace* face) {
        const auto target = component_record(face->ComponentIndex());
        const bool already_emitted = std::ranges::any_of(
            report.changes, [&target](const rhino_subd_change& row) { return row.added && row.target.type == target.type && row.target.index == target.index; });
        if (!already_emitted) {
            report.changes.push_back({.source = {}, .target = target, .added = true, .paired = false, .reserved = {}});
        }
    });
    const bool has_pairs = std::ranges::any_of(report.changes, &rhino_subd_change::paired);
    const bool all_paired = std::ranges::all_of(report.changes, &rhino_subd_change::paired);
    report.correspondence = report.changes.empty() || all_paired ? rhino_subd_correspondence_kind_exact
                            : has_pairs                          ? rhino_subd_correspondence_kind_partial
                                                                 : rhino_subd_correspondence_kind_unknown;
    return report;
}

auto separate_report(const ON_SimpleArray<ON_SubDComponentPtrPair>& separated, const ankerl::unordered_dense::set<unsigned>& original_vertices) -> Edit_report {
    Edit_report report{.correspondence = rhino_subd_correspondence_kind_exact};
    ankerl::unordered_dense::set<unsigned> seen_edges;
    ankerl::unordered_dense::set<unsigned> seen_vertices;
    std::ranges::for_each(separated, [&](const ON_SubDComponentPtrPair& pair) {
        const auto* const first = pair.First().Edge();
        const auto* const second = pair.Second().Edge();
        if (first == nullptr || second == nullptr) {
            return;
        }
        const bool added_edge = seen_edges.emplace(second->m_id).second;
        report.changes.push_back({.source = component_record(first->ComponentIndex()), .target = component_record(second->ComponentIndex()), .added = added_edge, .paired = true, .reserved = {}});
        std::ranges::for_each(std::array{0U, 1U}, [&](unsigned end) {
            const auto* const candidate = second->Vertex(end);
            if (candidate == nullptr || original_vertices.contains(candidate->m_id) || !seen_vertices.emplace(candidate->m_id).second) {
                return;
            }
            const auto* const v0 = first->Vertex(0U);
            const auto* const v1 = first->Vertex(1U);
            const auto* const origin = v0 != nullptr && (v1 == nullptr || candidate->ControlNetPoint().DistanceTo(v0->ControlNetPoint()) <= candidate->ControlNetPoint().DistanceTo(v1->ControlNetPoint()))
                ? v0
                : v1;
            report.changes.push_back({
                .source = origin != nullptr ? component_record(origin->ComponentIndex()) : rhino_component_index{},
                .target = component_record(candidate->ComponentIndex()),
                .added = true,
                .paired = origin != nullptr,
                .reserved = {}
            });
        });
    });
    return report;
}

auto component_of(const ON_SubD& subd, rhino_subd_component row) -> std::expected<ON_SubDComponentPtr, values::Rhino_error> {
    const auto index = ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(row.type), row.id};
    return values::require(index.IsSubDComponentIndex(), values::Rhino_error::invalid).and_then([&] -> std::expected<ON_SubDComponentPtr, values::Rhino_error> {
        const auto component = subd.ComponentPtrFromComponentIndex(index);
        return values::require(component.IsNotNull(), values::Rhino_error::out_of_range).transform([&] { return component.SetComponentDirection(row.reversed ? 1U : 0U); });
    });
}

auto edges_of(std::span<const ON_SubDComponentPtr> components) -> std::expected<ON_SimpleArray<ON_SubDEdgePtr>, values::Rhino_error> {
    return values::require(!components.empty() && std::ranges::all_of(components, [](ON_SubDComponentPtr component) { return component.EdgePtr().IsNotNull(); }), values::Rhino_error::mismatched)
        .and_then([&] { return values::simple_array_of(components, &ON_SubDComponentPtr::EdgePtr); });
}

// --- [EDITS]

auto boundary_edge(ON_SubDComponentPtr component) -> bool {
    const auto* const edge = component.Edge();
    return edge != nullptr && edge->FaceCount() == 1U;
}

auto single_edge(std::span<const ON_SubDComponentPtr> rows) -> std::expected<ON_SubDEdgePtr, values::Rhino_error> {
    const auto edge = rows.size() == 1U ? rows.front().EdgePtr() : ON_SubDEdgePtr::Null;
    return values::require(edge.IsNotNull(), values::Rhino_error::invalid).transform([edge] { return edge; });
}

auto single_face(std::span<const ON_SubDComponentPtr> rows) -> std::expected<std::reference_wrapper<ON_SubDFace>, values::Rhino_error> {
    return values::present(rows.size() == 1U ? rows.front().Face() : nullptr, values::Rhino_error::invalid);
}

auto placed(const rhino_point& point) -> std::expected<ON_3dPoint, values::Rhino_error> {
    const auto at = std::bit_cast<ON_3dPoint>(point);
    return values::require(at.IsValid() || at == ON_3dPoint::UnsetPoint, values::Rhino_error::invalid).transform([at] { return at; });
}

template <auto Edit>
auto on_plane(ON_SubD& subd, const rhino_subd_planar& planar) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const ON_Plane& plane, double distance) { std::invoke(Edit, subd, plane.plane_equation, distance); }, values::plane_of(planar.plane), values::positive(planar.distance));
}

auto expand_edges(ON_SubD& subd, const ON_SimpleArray<ON_SubDEdgePtr>& edges, const rhino_subd_expansion& args) -> std::expected<void, values::Rhino_error> {
    auto params = ON_SubDExpandEdgesParameters::Default;
    using enum ON_SubDExpandEdgesParameters::Style;
    const auto offsets = std::bit_cast<ON_Interval>(args.offsets);
    return values::enumerator_of(static_cast<ON_SubDExpandEdgesParameters::Style>(args.style)).and_then([&](auto style) {
        params.SetFaceStyle(style);
        params.SetFaceColor(args.has_color ? values::color_of(args.face_color) : ON_Color::UnsetColor);
        return values::require(style != Unset && (!params.IsHalfFaceStyle() || ON_SubDExpandEdgesParameters::IsValidForHalfOffset(edges))
                                   && (args.variable ? ON_SubDExpandEdgesParameters::IsValidVariableOffset(offsets) && ON_SubDExpandEdgesParameters::IsValidForVariableOffset(edges)
                                                     : ON_SubDExpandEdgesParameters::IsValidConstantOffset(offsets[0])),
            values::Rhino_error::out_of_range)
            .and_then([&] {
                args.variable ? params.SetVariableOffset(offsets) : params.SetConstantOffset(offsets[0]);
                return values::require(subd.ExpandEdges(edges, params), values::Rhino_error::declined);
            });
    });
}

auto symmetry_of(const rhino_subd_symmetry& args) -> std::expected<ON_Symmetry, values::Rhino_error> {
    const auto coordinates = args.world ? ON_Symmetry::Coordinates::World : ON_Symmetry::Coordinates::Object;
    return values::visit_enumerator(args.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_subd_symmetry_kind_reflect>) -> std::expected<ON_Symmetry, values::Rhino_error> {
                return values::plane_of(args.mirror).transform([&](const ON_Plane& plane) { return ON_Symmetry::CreateReflectSymmetry(plane.plane_equation, coordinates); });
            },
            [&](magic_enum::enum_constant<rhino_subd_symmetry_kind_rotate>) -> std::expected<ON_Symmetry, values::Rhino_error> {
                return values::line_of(args.axis).transform([&](ON_Line axis) { return ON_Symmetry::CreateRotateSymmetry(axis, args.rotations, coordinates); });
            },
            [&](magic_enum::enum_constant<rhino_subd_symmetry_kind_reflect_and_rotate>) -> std::expected<ON_Symmetry, values::Rhino_error> {
                return values::build_from([&](const ON_Plane& plane, ON_Line axis) { return ON_Symmetry::CreateReflectAndRotateSymmetry(plane.plane_equation, axis, args.rotations, coordinates); },
                    values::plane_of(args.mirror),
                    values::line_of(args.axis));
            }
        });
}

auto perform_edit(ON_SubD& subd, const rhino_subd_edit& edit, std::span<const ON_SubDComponentPtr> rows, bool report) -> std::expected<Edit_report, values::Rhino_error> {
    const auto& params = edit.parameters;
    const auto snapshot_if = [&] { return report ? snapshot_components(subd) : ankerl::unordered_dense::set<std::uint64_t>{}; };
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_patch>) -> std::expected<Edit_report, values::Rhino_error> {
                return values::build_from(
                    [&](const ON_SimpleArray<ON_SubDEdgePtr>& edges, ON_SubD::PatchStyle style, ON_SubDEdgeTag tag) -> std::expected<Edit_report, values::Rhino_error> {
                        return values::require(style != ON_SubD::PatchStyle::Unset && std::ranges::all_of(rows, boundary_edge), values::Rhino_error::invalid).and_then([&] {
                            ankerl::unordered_dense::set<unsigned> boundary_edges;
                            ankerl::unordered_dense::set<unsigned> boundary_vertices;
                            if (report) {
                                subd.ClearComponentMarks();
                                std::ranges::for_each(edges, [&](ON_SubDEdgePtr edge_ptr) {
                                    if (const auto* const edge = edge_ptr.Edge(); edge != nullptr) {
                                        boundary_edges.emplace(edge->m_id);
                                        std::ranges::for_each(std::array{0U, 1U}, [&](unsigned end) {
                                            if (const auto* const vertex = edge->Vertex(end); vertex != nullptr) {
                                                boundary_vertices.emplace(vertex->m_id);
                                            }
                                        });
                                    }
                                });
                            }
                            return values::require(subd.AutoMultiPatch(style, tag, edges, report) > 0U, values::Rhino_error::declined).transform([&] {
                                subd.ClearEvaluationCache();
                                return report ? patch_report(edges, boundary_edges, boundary_vertices) : Edit_report{};
                            });
                        });
                    },
                    edges_of(rows),
                    values::enumerator_of(static_cast<ON_SubD::PatchStyle>(params.patch.style)),
                    values::enumerator_of(static_cast<ON_SubDEdgeTag>(params.patch.edge_tag)));
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_weld>) -> std::expected<Edit_report, values::Rhino_error> {
                const auto& [count, location, tag, _] = params.join;
                return values::require(ON_Interval::ZeroToOne.Includes(location), values::Rhino_error::out_of_range)
                    .and_then([&] { return values::require(count != 0U && count <= rows.size() && rows.size() - count == count, values::Rhino_error::mismatched); })
                    .and_then([&] {
                        return values::build_from(
                            [&](const ON_SimpleArray<ON_SubDEdgePtr>& first, const ON_SimpleArray<ON_SubDEdgePtr>& second, ON_SubDEdgeTag edge_tag) {
                                const auto left = first | std::views::transform(&ON_SubDEdgePtr::EdgeId) | std::ranges::to<ankerl::unordered_dense::set<unsigned>>();
                                return values::require(std::ranges::all_of(rows, boundary_edge) && std::ranges::none_of(second, [&](ON_SubDEdgePtr edge) { return left.contains(edge.EdgeId()); }),
                                    values::Rhino_error::invalid)
                                    .and_then([&] {
                                        const auto before = snapshot_if();
                                        return values::require(subd.CombineBoundaryEdgeChains(first, second, location, edge_tag) > 0U, values::Rhino_error::declined).transform([&] {
                                            subd.ClearEvaluationCache();
                                            return report ? unknown_added(subd, before) : Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown};
                                        });
                                    });
                            },
                            edges_of(rows.first(count)),
                            edges_of(rows.subspan(count)),
                            values::enumerator_of(static_cast<ON_SubDEdgeTag>(tag)));
                    });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_extrude>) -> std::expected<Edit_report, values::Rhino_error> {
                const auto& [transform, boundary_edges, permit_non_manifold, _] = params.extrusion;
                return values::require(!rows.empty(), values::Rhino_error::invalid).and_then([&] { return values::check(std::bit_cast<ON_Xform>(transform)); }).and_then([&](const ON_Xform& by) {
                    const auto before = snapshot_if();
                    return values::require(subd.ExtrudeComponents(by, rows.data(), rows.size(), boundary_edges, permit_non_manifold) > 0, values::Rhino_error::declined).transform([&] {
                        subd.ClearEvaluationCache();
                        return report ? unknown_added(subd, before) : Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown};
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_expand>) -> std::expected<Edit_report, values::Rhino_error> {
                return edges_of(rows).and_then([&](const ON_SimpleArray<ON_SubDEdgePtr>& edges) {
                    const auto before = snapshot_if();
                    return expand_edges(subd, edges, params.expansion).transform([&] {
                        subd.ClearEvaluationCache();
                        return report ? unknown_added(subd, before) : Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown};
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_separate>) -> std::expected<Edit_report, values::Rhino_error> {
                return values::require(
                    !rows.empty() && std::ranges::all_of(rows, [](ON_SubDComponentPtr row) static { return row.Edge() != nullptr && row.Edge()->FaceCount() == 2U; }), values::Rhino_error::invalid)
                    .and_then([&] { return values::simple_array_of(rows); })
                    .and_then([&](const ON_SimpleArray<ON_SubDComponentPtr>& edges) {
                        ankerl::unordered_dense::set<unsigned> original_vertices;
                        if (report) {
                            std::ranges::for_each(rows, [&](ON_SubDComponentPtr row) {
                                if (const auto* const edge = row.Edge(); edge != nullptr) {
                                    std::ranges::for_each(std::array{0U, 1U}, [&](unsigned end) {
                                        if (const auto* const vertex = edge->Vertex(end); vertex != nullptr) {
                                            original_vertices.emplace(vertex->m_id);
                                        }
                                    });
                                }
                            });
                        }
                        ON_SimpleArray<ON_SubDComponentPtrPair> separated;
                        return values::require(subd.SeparateInteriorEdges(edges, report ? &separated : nullptr) > 0U, values::Rhino_error::declined).transform([&] {
                            subd.ClearEvaluationCache();
                            return report ? separate_report(separated, original_vertices) : Edit_report{};
                        });
                    });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_merge>) -> std::expected<Edit_report, values::Rhino_error> {
                const auto& [distance, aspect, angle, boundaries, crease, smooth, _] = params.merge;
                return values::require(ON_IsValid(distance) && distance >= 0.0 && ON_IsValid(aspect) && aspect >= 0.0 && ON_Interval{0.0, ON_HALFPI}.Includes(angle), values::Rhino_error::out_of_range)
                    .and_then([&] { return values::require(subd.MergeColinearEdges(boundaries, crease, smooth, distance, aspect, std::sin(angle)) > 0, values::Rhino_error::declined); })
                    .transform([&] {
                        subd.ClearEvaluationCache();
                        return Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown};
                    });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_split_edge>) -> std::expected<Edit_report, values::Rhino_error> {
                return values::build_from(
                    [&](ON_3dPoint at, ON_SubDEdgePtr edge) -> std::expected<Edit_report, values::Rhino_error> {
                        const auto source = component_record(edge.Edge()->ComponentIndex());
                        const auto inserted = subd.SplitEdge(edge, at, 1U);
                        return values::require(inserted.IsNotNull(), values::Rhino_error::declined).transform([&] {
                            subd.ClearEvaluationCache();
                            subd.UpdateEdgeSectorCoefficients(true);
                            Edit_report result{};
                            if (report) {
                                result.changes.push_back({.source = source, .target = source, .added = false, .paired = true, .reserved = {}});
                                if (const auto* const vertex = inserted.RelativeVertex(0); vertex != nullptr) {
                                    result.changes.push_back({.source = source, .target = component_record(vertex->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                }
                                if (const auto* const added_edge = inserted.Edge(); added_edge != nullptr) {
                                    result.changes.push_back({.source = source, .target = component_record(added_edge->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                }
                            }
                            return result;
                        });
                    },
                    placed(params.point),
                    single_edge(rows));
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_spin_edge>) -> std::expected<Edit_report, values::Rhino_error> {
                return single_edge(rows).and_then([&](ON_SubDEdgePtr edge) {
                    const auto source = component_record(edge.Edge()->ComponentIndex());
                    const auto spun = subd.SpinEdge(edge, params.clockwise);
                    return values::require(spun.IsNotNull(), values::Rhino_error::declined).transform([&] {
                        subd.ClearEvaluationCache();
                        Edit_report result{};
                        if (report && spun.Edge() != nullptr) {
                            result.changes.push_back({.source = source, .target = component_record(spun.Edge()->ComponentIndex()), .added = false, .paired = true, .reserved = {}});
                        }
                        return result;
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_split_face>) -> std::expected<Edit_report, values::Rhino_error> {
                return single_face(rows).and_then([&](ON_SubDFace& face) {
                    const auto [from, to] = params.split_face;
                    return values::require(from < face.EdgeCount() && to < face.EdgeCount() && from != to, values::Rhino_error::out_of_range).and_then([&] {
                        const auto original_id = face.m_id;
                        const auto source = component_record(face.ComponentIndex());
                        const auto inserted = subd.SplitFace(&face, from, to, 1U);
                        return values::require(inserted.IsNotNull(), values::Rhino_error::declined).transform([&] {
                            subd.ClearEvaluationCache();
                            Edit_report result{};
                            if (report) {
                                result.changes.push_back({.source = source, .target = source, .added = false, .paired = true, .reserved = {}});
                                if (const auto* const added_edge = inserted.Edge(); added_edge != nullptr) {
                                    result.changes.push_back({.source = source, .target = component_record(added_edge->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                }
                                const auto* const side_one = inserted.RelativeFace(1);
                                const auto* const side_zero = inserted.RelativeFace(0);
                                const auto* const added_face = side_one != nullptr && side_one->m_id != original_id ? side_one
                                                               : side_zero != nullptr && side_zero->m_id != original_id ? side_zero
                                                                                                                        : nullptr;
                                if (added_face != nullptr) {
                                    result.changes.push_back({.source = source, .target = component_record(added_face->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                }
                            }
                            return result;
                        });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_symmetry>) -> std::expected<Edit_report, values::Rhino_error> {
                return symmetry_of(params.symmetry).and_then([&](const ON_Symmetry& symmetry) {
                    return values::require(symmetry.IsSet(), values::Rhino_error::invalid).and_then([&] {
                        const auto before = snapshot_if();
                        return values::require(subd.MakeSymmetric(symmetry), values::Rhino_error::declined).transform([&] {
                            subd.ClearEvaluationCache();
                            return report ? symmetry_report(subd, before) : Edit_report{};
                        });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_follow_symmetry>) -> std::expected<Edit_report, values::Rhino_error> {
                return values::require(std::ranges::all_of(rows, [](ON_SubDComponentPtr row) static { return row.Vertex() != nullptr; }), values::Rhino_error::invalid)
                    .and_then([&] { return values::simple_array_of(rows, &ON_SubDComponentPtr::ComponentId); })
                    .and_then([&](const ON_SimpleArray<unsigned int>& vertices) {
                        const auto before = snapshot_if();
                        return values::require(subd.UpdateSymmetry(vertices, params.permit_topology_change), values::Rhino_error::declined).transform([&] {
                            subd.ClearEvaluationCache();
                            return report ? symmetry_report(subd, before) : Edit_report{};
                        });
                    });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_fan_face>) -> std::expected<Edit_report, values::Rhino_error> {
                return values::build_from(
                    [&](ON_3dPoint at, ON_SubDFace& face) -> std::expected<Edit_report, values::Rhino_error> {
                        const auto original_id = face.m_id;
                        const auto source = component_record(face.ComponentIndex());
                        const auto* const hub = subd.ReplaceFaceWithTriangleFan(&face, at, false);
                        return values::require(hub != nullptr, values::Rhino_error::declined).transform([&] {
                            subd.ClearEvaluationCache();
                            Edit_report result{};
                            if (report) {
                                result.changes.push_back({.source = source, .target = source, .added = false, .paired = true, .reserved = {}});
                                result.changes.push_back({.source = source, .target = component_record(hub->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                std::ranges::for_each(std::views::indices(hub->EdgeCount()), [&](unsigned index) {
                                    if (const auto* const spoke = hub->Edge(index); spoke != nullptr) {
                                        result.changes.push_back({.source = source, .target = component_record(spoke->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                    }
                                });
                                std::ranges::for_each(std::views::indices(hub->FaceCount()), [&](unsigned index) {
                                    if (const auto* const triangle = hub->Face(index); triangle != nullptr && triangle->m_id != original_id) {
                                        result.changes.push_back({.source = source, .target = component_record(triangle->ComponentIndex()), .added = true, .paired = true, .reserved = {}});
                                    }
                                });
                            }
                            return result;
                        });
                    },
                    placed(params.point),
                    single_face(rows));
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_merge_consecutive>) -> std::expected<Edit_report, values::Rhino_error> {
                return values::require(rows.size() == 2U, values::Rhino_error::invalid).and_then([&] { return edges_of(rows); }).and_then([&](const ON_SimpleArray<ON_SubDEdgePtr>& edges) {
                    const auto first = component_record(edges[0].Edge()->ComponentIndex());
                    const auto second = component_record(edges[1].Edge()->ComponentIndex());
                    const auto merged = subd.MergeConsecutiveEdges(edges[0], edges[1]);
                    return values::require(merged.IsNotNull(), values::Rhino_error::declined).transform([&] {
                        subd.ClearEvaluationCache();
                        Edit_report result{};
                        if (report && merged.Edge() != nullptr) {
                            const auto target = component_record(merged.Edge()->ComponentIndex());
                            result.changes.push_back({.source = first, .target = target, .added = false, .paired = true, .reserved = {}});
                            result.changes.push_back({.source = second, .target = target, .added = false, .paired = true, .reserved = {}});
                        }
                        return result;
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_cull_degenerate>) -> std::expected<Edit_report, values::Rhino_error> {
                subd.RemoveZeroLengthEdges();
                subd.ClearEvaluationCache();
                return Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown};
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_remove_creases>) -> std::expected<Edit_report, values::Rhino_error> {
                subd.RemoveAllCreases();
                subd.ClearEvaluationCache();
                return Edit_report{};
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_project_to_plane>) -> std::expected<Edit_report, values::Rhino_error> {
                return on_plane<&ON_SubD::ProjectVerticesToPlane>(subd, params.planar).transform([&] {
                    subd.ClearEvaluationCache();
                    return Edit_report{};
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_delete_on_plane>) -> std::expected<Edit_report, values::Rhino_error> {
                return on_plane<&ON_SubD::DeleteFacesOnPlane>(subd, params.planar).transform([&] {
                    subd.ClearEvaluationCache();
                    return Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown};
                });
            }
        });
}

auto edit_topology(ON_SubD& subd, const rhino_subd_edit& request, std::span<const rhino_subd_component> rows, bool report) -> std::expected<Edit_report, values::Rhino_error> {
    const std::scoped_lock serialized{subd_lock_for(subd)};
    return values::traverse(rows, [&](rhino_subd_component row) { return component_of(subd, row); }).and_then([&](const std::vector<ON_SubDComponentPtr>& selected) {
        const auto marked = [&] {
            ON_SimpleArray<ON_SubDComponentPtr> components;
            subd.GetMarkedComponents(true, 0, true, true, true, components);
            return components | std::views::transform(&ON_SubDComponentPtr::ComponentIndex) | std::ranges::to<std::vector>();
        }();
        const auto restore = boost::scope::make_scope_exit([&] noexcept {
            values::contain([&] {
                subd.ClearComponentMarks();
                std::ranges::for_each(marked | std::views::transform([&](const ON_COMPONENT_INDEX& id) {
                    return subd.ComponentPtrFromComponentIndex(id);
                }) | std::views::filter([](ON_SubDComponentPtr component) static { return component.IsNotNull(); }),
                    [](ON_SubDComponentPtr component) static { component.SetMark(true); });
            });
        });
        return perform_edit(subd, request, selected, report);
    });
}

// --- [SYMMETRY]

auto symmetry_state_of(const ON_SubD& subd) -> std::expected<rhino_subd_symmetry_state, values::Rhino_error> {
    const auto& symmetry = subd.Symmetry();
    const auto axis = symmetry.RotationAxis();
    return values::require(symmetry.IsSet(), values::Rhino_error::declined)
        .and_then([&] { return values::present(symmetry_kinds.encode(symmetry.SymmetryType()), values::Rhino_error::unsupported); })
        .transform([&](rhino_subd_symmetry_kind kind) {
            return rhino_subd_symmetry_state{
                .symmetry =
                    {.mirror = values::filled(ON_Plane{}, values::Rhino_error::invalid, [&](ON_Plane& plane) { return plane.CreateFromEquation(symmetry.ReflectionPlane()); })
                            .transform(values::plane_record)
                            .value_or(rhino_plane{}),
                        .axis = {.from = std::bit_cast<rhino_point>(axis.from), .to = std::bit_cast<rhino_point>(axis.to)},
                        .kind = kind,
                        .rotations = symmetry.RotationCount(),
                        .world = symmetry.SymmetryCoordinates() == ON_Symmetry::Coordinates::World,
                        .reserved = {}},
                .holds = subd.ContentIsSymmetric(),
                .reserved = {}
            };
        });
}

auto symmetry_sets_of(const ON_SubD& subd, std::span<const rhino_component_index> components) -> std::expected<std::vector<rhino_component_index>, values::Rhino_error> {
    return values::simple_array_of(components, [](const rhino_component_index& row) static {
        return std::bit_cast<ON_COMPONENT_INDEX>(row);
    }).transform([&](ON_SimpleArray<ON_COMPONENT_INDEX> listed) {
        subd.AddSymmetrySetsToComponentList(true, true, true, listed);
        return listed | std::views::transform([](const ON_COMPONENT_INDEX& index) static { return std::bit_cast<rhino_component_index>(index); }) | std::ranges::to<std::vector>();
    });
}

// --- [PREVIEWS]

auto show_subd(const CRhinoSubDObject& target, CRhinoDoc& doc, std::optional<std::reference_wrapper<const ON_SubD>> geometry) -> void {
    const auto dynamic_preview = [&] {
        ON_SubDRef held;
        held.CopySubD(geometry->get());
        target.SetDynamicDisplayForExperts(held);
    };
    geometry ? dynamic_preview() : target.ClearDynamicDisplayForExperts();
    doc.Regen();
}

// --- [PATCHES]

auto patches_of(const ON_SubD& subd, ON_SubD::NurbsSurfaceType kind, ON_SimpleArray<int>& regions, ON_SimpleArray<ON_Geometry*>& surfaces) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_SubDFaceRegionAndNurbs> patches;
    const auto discard = boost::scope::scope_exit{[&patches] { std::ranges::for_each(patches, std::default_delete<ON_NurbsSurface>{}, &ON_SubDFaceRegionAndNurbs::m_nurbs_surface); }};
    subd.GetSurfaceNurbs(kind, patches);
    const auto count = patches.UnsignedCount();
    constexpr auto stride = 2U + ON_SubDComponentRegionIndex::IndexCapacity;
    const auto valid_patch = [](const ON_SubDFaceRegionAndNurbs& patch) {
        return patch.m_nurbs_surface != nullptr && patch.m_face_region.m_face_region.m_region_index.m_subdivision_count <= ON_SubDComponentRegionIndex::IndexCapacity;
    };
    ON_SimpleArray<int> addresses;
    ON_SimpleArray<ON_Geometry*> geometry;
    return values::require(std::ranges::all_of(patches, valid_patch), values::Rhino_error::failed)
        .and_then([&] { return values::require(count <= std::numeric_limits<int>::max() / stride, values::Rhino_error::out_of_range); })
        .and_then([&] { return values::require(count == 0 || (addresses.Reserve(std::size_t{count} * stride) && geometry.Reserve(count)), values::Rhino_error::out_of_memory); })
        .transform([&] {
            std::ranges::for_each(patches, [&](ON_SubDFaceRegionAndNurbs& patch) {
                const auto& face = patch.m_face_region.m_face_region;
                addresses.Append(std::bit_cast<int>(face.m_level0_component_id));
                addresses.Append(face.m_region_index.m_subdivision_count);
                std::ranges::for_each(face.m_region_index.m_index, [&](unsigned short index) { addresses.Append(index); });
                geometry.Append(std::exchange(patch.m_nurbs_surface, nullptr));
            });
            regions = std::move(addresses);
            surfaces = std::move(geometry);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDITS]

extern "C" rhino_status rhino_subd_edit_apply(void* staged, const rhino_subd_edit* edit, rhino_rows added) noexcept {
    return values::boundary(
        [receiver = values::receiver_of(added)](ON_Object& lent, const rhino_subd_edit& request) {
            return values::build_from([&](ON_SubD& subd, std::span<const rhino_subd_component> rows) { return edit_topology(subd, request, rows, receiver.has_value()); },
                values::present(ON_SubD::Cast(&lent), values::Rhino_error::mismatched),
                values::elements_of(request.components, request.count))
                .transform([&receiver](const Edit_report& report) {
                    std::ranges::for_each(receiver, [&](const rhino_rows& held) {
                        const auto created = report.changes | std::views::filter(&rhino_subd_change::added) | std::views::transform(&rhino_subd_change::target) | std::ranges::to<std::vector>();
                        values::deliver(held, created);
                    });
                });
        },
        values::borrowed(static_cast<ON_Object*>(staged)),
        values::borrowed(edit));
}

extern "C" rhino_status rhino_subd_edit_apply_tracked(void* staged, const rhino_subd_edit* edit, rhino_rows changes, rhino_subd_correspondence_kind* _Nullable correspondence) noexcept {
    return values::boundary(
        [receiver = values::receiver_of(changes), kind = values::borrowed(correspondence)](ON_Object& lent, const rhino_subd_edit& request) {
            std::ranges::for_each(kind, [](rhino_subd_correspondence_kind& out) static noexcept { out = rhino_subd_correspondence_kind_unknown; });
            return values::build_from([&](ON_SubD& subd, std::span<const rhino_subd_component> rows) { return edit_topology(subd, request, rows, receiver.has_value()); },
                values::present(ON_SubD::Cast(&lent), values::Rhino_error::mismatched),
                values::elements_of(request.components, request.count))
                .transform([&](const Edit_report& report) {
                    std::ranges::for_each(kind, [&](rhino_subd_correspondence_kind& out) { out = report.correspondence; });
                    std::ranges::for_each(receiver, [&](const rhino_rows& held) { values::deliver(held, report.changes); });
                });
        },
        values::borrowed(static_cast<ON_Object*>(staged)),
        values::borrowed(edit));
}

extern "C" rhino_status rhino_subd_preview_set(rhino_object object, const void* _Nullable staged) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] {
            return values::build_from(show_subd,
                values::object_of(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoSubDObject>(found); }),
                values::document_of(object.document),
                values::decode_optional(values::borrowed(static_cast<const ON_Object*>(staged)), [](const ON_Object& lent) static { return values::as<ON_SubD>(lent); }));
        });
    });
}

// --- [SYMMETRY]

extern "C" rhino_status rhino_subd_symmetry_read(const void* subd, rhino_subd_symmetry_state* state) noexcept {
    return values::boundary(values::borrowed(state), [=] { return values::as<ON_SubD>(subd).and_then(symmetry_state_of); });
}

extern "C" rhino_status rhino_subd_symmetry_sets_read(const void* subd, const rhino_component_index* _Nullable components, size_t count, rhino_rows sets) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from(symmetry_sets_of, values::as<ON_SubD>(subd), values::elements_of(components, count)).transform([&receiver](const std::vector<rhino_component_index>& listed) {
                values::deliver(receiver, listed);
            });
        },
        values::receiver_of(sets));
}

// --- [PATCHES]

extern "C" rhino_status rhino_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces) noexcept {
    return values::boundary(
        [=](ON_SimpleArray<int>& addresses, ON_SimpleArray<ON_Geometry*>& geometry) {
            return values::build_from(
                [&](const ON_SubD& source, ON_SubD::NurbsSurfaceType patch_kind) {
                    return values::require(patch_kind != ON_SubD::NurbsSurfaceType::Unset, values::Rhino_error::invalid).and_then([&] { return patches_of(source, patch_kind, addresses, geometry); });
                },
                values::as<ON_SubD>(subd),
                values::enumerator_of(static_cast<ON_SubD::NurbsSurfaceType>(size)));
        },
        values::borrowed(static_cast<ON_SimpleArray<int>*>(regions)),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

}
