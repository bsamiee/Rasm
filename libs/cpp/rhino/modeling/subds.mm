#include "rhino/modeling/subds.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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

#include "rhino/modeling/traversals.hpp"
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

struct Seed_face {
    std::reference_wrapper<const ON_SubDFace> face;
    rhino_component_index source;
};

struct Edge_pair {
    std::reference_wrapper<const ON_SubDEdge> first;
    std::reference_wrapper<const ON_SubDEdge> second;
};

struct Separate_scan {
    ankerl::unordered_dense::set<unsigned> seen_edges{};
    ankerl::unordered_dense::set<unsigned> seen_vertices{};
    std::vector<rhino_subd_change> changes{};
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

constexpr auto added_change(rhino_component_index target, std::optional<rhino_component_index> source = std::nullopt) noexcept -> rhino_subd_change {
    return {.source = source.value_or(rhino_component_index{}), .target = target, .added = true, .paired = source.has_value(), .reserved = {}};
}

constexpr auto updated_change(rhino_component_index source, rhino_component_index target) noexcept -> rhino_subd_change {
    return {.source = source, .target = target, .added = false, .paired = true, .reserved = {}};
}

auto correspondence_of(std::span<const rhino_subd_change> changes) noexcept -> rhino_subd_correspondence_kind {
    const auto paired = static_cast<std::size_t>(std::ranges::count_if(changes, &rhino_subd_change::paired));
    return changes.empty() || paired == changes.size() ? rhino_subd_correspondence_kind_exact
           : paired > 0U                               ? rhino_subd_correspondence_kind_partial
                                                       : rhino_subd_correspondence_kind_unknown;
}

auto components_of(const ON_SubD& subd) -> std::vector<ON_SubDComponentPtr> {
    const auto total = std::size_t{subd.VertexCount()} + subd.EdgeCount() + subd.FaceCount();
    std::vector<ON_SubDComponentPtr> items;
    items.reserve(total);
    ON_SubDComponentIterator cursor{subd};
    cursor.FirstComponent();
    std::ranges::for_each(std::views::indices(total), [&](auto) { items.push_back(++cursor); });
    std::erase_if(items, [](ON_SubDComponentPtr component) static noexcept { return component.IsNull(); });
    return items;
}

auto snapshot_components(const ON_SubD& subd) -> ankerl::unordered_dense::set<std::uint64_t> {
    return components_of(subd)
           | std::views::transform([](ON_SubDComponentPtr component) static noexcept { return component_key(component.ComponentIndex()); })
           | std::ranges::to<ankerl::unordered_dense::set<std::uint64_t>>();
}

auto endpoint_ids_of(const auto& edges) -> ankerl::unordered_dense::set<unsigned> {
    return edges
           | std::views::transform([](const auto& item) static { return values::borrowed(item.Edge()); })
           | std::views::join
           | std::views::transform([](const ON_SubDEdge& edge) static {
                 return std::views::indices(2U)
                        | std::views::transform([&edge](unsigned end) { return values::borrowed(edge.Vertex(end)); })
                        | std::views::join
                        | std::views::transform([](const ON_SubDVertex& vertex) static noexcept { return vertex.m_id; });
             })
           | std::views::join
           | std::views::common | std::ranges::to<ankerl::unordered_dense::set<unsigned>>();
}

auto unknown_added(const ON_SubD& subd, const ankerl::unordered_dense::set<std::uint64_t>& existing) -> Edit_report {
    return {
        .changes = components_of(subd)
                   | std::views::transform(&ON_SubDComponentPtr::ComponentIndex)
                   | std::views::filter([&existing](const ON_COMPONENT_INDEX& id) { return !existing.contains(component_key(id)); })
                   | std::views::transform([](const ON_COMPONENT_INDEX& id) static noexcept { return added_change(component_record(id)); })
                   | std::ranges::to<std::vector>(),
        .correspondence = rhino_subd_correspondence_kind_unknown
    };
}

auto symmetry_report(const ON_SubD& subd, const ankerl::unordered_dense::set<std::uint64_t>& existing) -> Edit_report {
    auto changes = components_of(subd)
                   | std::views::filter([&existing](ON_SubDComponentPtr component) { return !existing.contains(component_key(component.ComponentIndex())); })
                   | std::views::transform([&](ON_SubDComponentPtr component) {
                         ON_SimpleArray<ON_SubDComponentPtr> set;
                         const auto id = component.ComponentIndex();
                         const bool matched = subd.GetSymmetrySet(component, true, set) >= 2U && set[0].IsNotNull() && set[0].ComponentIndex() != id
                                              && existing.contains(component_key(set[0].ComponentIndex()));
                         return added_change(component_record(id), matched ? std::optional{component_record(set[0].ComponentIndex())} : std::nullopt);
                     })
                   | std::ranges::to<std::vector>();
    const auto correspondence = correspondence_of(changes);
    return {.changes = std::move(changes), .correspondence = correspondence};
}

auto expand_patch_frontier(std::vector<std::reference_wrapper<const ON_SubDFace>>& frontier,
    ankerl::unordered_dense::set<unsigned>& seen_faces,
    ankerl::unordered_dense::set<unsigned>& seen_edges,
    ankerl::unordered_dense::set<unsigned>& seen_vertices,
    const ankerl::unordered_dense::set<unsigned>& boundary_edges,
    const ankerl::unordered_dense::set<unsigned>& boundary_vertices,
    Edit_report& report) -> void {
    drain(frontier, [&](std::reference_wrapper<const ON_SubDFace> entry) {
        const auto& face = entry.get();
        const auto face_edges = [&face] {
            return std::views::indices(face.EdgeCount())
                   | std::views::transform([&face](unsigned index) { return values::borrowed(face.Edge(index)); })
                   | std::views::join;
        };
        auto new_edges = face_edges() | std::views::filter([&](const ON_SubDEdge& edge) { return !boundary_edges.contains(edge.m_id) && !seen_edges.contains(edge.m_id); });
        std::ranges::for_each(new_edges, [&](const ON_SubDEdge& edge) {
            seen_edges.emplace(edge.m_id);
            report.changes.push_back(added_change(component_record(edge.ComponentIndex())));
        });
        auto neighbor_faces = face_edges()
                              | std::views::transform([](const ON_SubDEdge& edge) static {
                                    return std::views::indices(edge.FaceCount())
                                           | std::views::transform([&edge](unsigned side) { return values::borrowed(edge.Face(side)); })
                                           | std::views::join;
                                })
                              | std::views::join
                              | std::views::filter([&](const ON_SubDFace& neighbor) { return neighbor.Mark() && !seen_faces.contains(neighbor.m_id); });
        std::ranges::for_each(neighbor_faces, [&](const ON_SubDFace& neighbor) {
            seen_faces.emplace(neighbor.m_id);
            frontier.push_back(std::cref(neighbor));
            report.changes.push_back(added_change(component_record(neighbor.ComponentIndex())));
        });
        auto new_vertices = std::views::indices(face.EdgeCount())
                            | std::views::transform([&face](unsigned index) { return values::borrowed(face.Vertex(index)); })
                            | std::views::join
                            | std::views::filter([&](const ON_SubDVertex& vertex) { return !boundary_vertices.contains(vertex.m_id) && !seen_vertices.contains(vertex.m_id); });
        std::ranges::for_each(new_vertices, [&](const ON_SubDVertex& vertex) {
            seen_vertices.emplace(vertex.m_id);
            report.changes.push_back(added_change(component_record(vertex.ComponentIndex())));
        });
    });
}

auto patch_report(const ON_SimpleArray<ON_SubDEdgePtr>& boundary,
    const ankerl::unordered_dense::set<unsigned>& boundary_edges,
    const ankerl::unordered_dense::set<unsigned>& boundary_vertices) -> Edit_report {
    Edit_report report{};
    ankerl::unordered_dense::set<unsigned> seen_faces;
    ankerl::unordered_dense::set<unsigned> seen_edges;
    ankerl::unordered_dense::set<unsigned> seen_vertices;
    const auto seeded = boundary
                        | std::views::transform([](ON_SubDEdgePtr edge_ptr) static { return values::borrowed(edge_ptr.Edge()); })
                        | std::views::join
                        | std::views::transform([](const ON_SubDEdge& edge) static {
                              const auto source = component_record(edge.ComponentIndex());
                              return std::views::indices(edge.FaceCount())
                                     | std::views::transform([&edge](unsigned index) { return values::borrowed(edge.Face(index)); })
                                     | std::views::join
                                     | std::views::filter(&ON_SubDFace::Mark)
                                     | std::views::transform([source](const ON_SubDFace& face) { return Seed_face{.face = std::cref(face), .source = source}; });
                          })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    report.changes.reserve(seeded.size());
    std::ranges::for_each(seeded, [&](const Seed_face& seed) {
        const auto& face = seed.face.get();
        const bool first_seen = seen_faces.emplace(face.m_id).second;
        report.changes.push_back({.source = seed.source, .target = component_record(face.ComponentIndex()), .added = first_seen, .paired = true, .reserved = {}});
    });
    auto frontier = std::views::zip(seeded, report.changes)
                    | std::views::filter([](const auto& pair) static noexcept { return std::get<1>(pair).added; })
                    | std::views::transform([](const auto& pair) static noexcept { return std::get<0>(pair).face; })
                    | std::ranges::to<std::vector>();
    expand_patch_frontier(frontier, seen_faces, seen_edges, seen_vertices, boundary_edges, boundary_vertices, report);
    report.correspondence = correspondence_of(report.changes);
    return report;
}

auto separate_report(const ON_SimpleArray<ON_SubDComponentPtrPair>& separated, const ankerl::unordered_dense::set<unsigned>& original_vertices) -> Edit_report {
    auto valid_pairs = separated
                       | std::views::transform([](const ON_SubDComponentPtrPair& pair) static -> std::optional<Edge_pair> {
                             const auto first = values::borrowed(pair.First().Edge());
                             const auto second = values::borrowed(pair.Second().Edge());
                             return first && second ? std::optional{Edge_pair{.first = std::cref(*first), .second = std::cref(*second)}} : std::nullopt;
                         })
                       | std::views::join;
    auto scan = std::ranges::fold_left(valid_pairs, Separate_scan{}, [&original_vertices](Separate_scan held, const Edge_pair& pair) {
        const auto& first = pair.first.get();
        const auto& second = pair.second.get();
        const bool added_edge = held.seen_edges.emplace(second.m_id).second;
        held.changes.push_back({.source = component_record(first.ComponentIndex()), .target = component_record(second.ComponentIndex()), .added = added_edge, .paired = true, .reserved = {}});
        auto added_vertices = std::views::indices(2U)
                              | std::views::transform([&second](unsigned end) { return values::borrowed(second.Vertex(end)); })
                              | std::views::join
                              | std::views::filter([&](const ON_SubDVertex& candidate) { return !original_vertices.contains(candidate.m_id) && !held.seen_vertices.contains(candidate.m_id); });
        std::ranges::for_each(added_vertices, [&](const ON_SubDVertex& candidate) {
            held.seen_vertices.emplace(candidate.m_id);
            const auto origin = std::ranges::fold_left_first(
                std::views::indices(2U)
                    | std::views::transform([&first](unsigned slot) { return values::borrowed(first.Vertex(slot)); })
                    | std::views::join
                    | std::views::transform([](const ON_SubDVertex& vertex) static noexcept { return std::cref(vertex); }),
                [&candidate](std::reference_wrapper<const ON_SubDVertex> best, std::reference_wrapper<const ON_SubDVertex> next) {
                    return candidate.ControlNetPoint().DistanceTo(next.get().ControlNetPoint()) < candidate.ControlNetPoint().DistanceTo(best.get().ControlNetPoint()) ? next : best;
                })
                .transform([](std::reference_wrapper<const ON_SubDVertex> found) static noexcept { return component_record(found.get().ComponentIndex()); });
            held.changes.push_back(added_change(component_record(candidate.ComponentIndex()), origin));
        });
        return held;
    });
    const auto correspondence = correspondence_of(scan.changes);
    return {.changes = std::move(scan.changes), .correspondence = correspondence};
}

auto component_of(const ON_SubD& subd, rhino_subd_component row) -> std::expected<ON_SubDComponentPtr, values::Rhino_error> {
    const auto index = ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(row.type), row.id};
    return values::require(index.IsSubDComponentIndex(), values::Rhino_error::invalid).and_then([&] -> std::expected<ON_SubDComponentPtr, values::Rhino_error> {
        const auto component = subd.ComponentPtrFromComponentIndex(index);
        return values::require(component.IsNotNull(), values::Rhino_error::out_of_range).transform([&] { return component.SetComponentDirection(row.reversed ? 1U : 0U); });
    });
}

auto edges_of(std::span<const ON_SubDComponentPtr> components) -> std::expected<ON_SimpleArray<ON_SubDEdgePtr>, values::Rhino_error> {
    return values::require(!components.empty() && std::ranges::all_of(components, [](ON_SubDComponentPtr component) static { return component.EdgePtr().IsNotNull(); }), values::Rhino_error::mismatched)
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
                            subd.ClearComponentMarks();
                            const auto boundary_edges = report
                                ? (edges | std::views::transform(&ON_SubDEdgePtr::EdgeId) | std::ranges::to<ankerl::unordered_dense::set<unsigned>>())
                                : ankerl::unordered_dense::set<unsigned>{};
                            const auto boundary_vertices = report ? endpoint_ids_of(edges) : ankerl::unordered_dense::set<unsigned>{};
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
                        const auto original_vertices = report ? endpoint_ids_of(rows) : ankerl::unordered_dense::set<unsigned>{};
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
                            subd.UpdateEdgeSectorCoefficients(true);
                            subd.ClearEvaluationCache();
                            const auto build_report = [&] {
                                const auto vertex =
                                    values::borrowed(inserted.RelativeVertex(0)).transform([source](const ON_SubDVertex& held) { return added_change(component_record(held.ComponentIndex()), source); });
                                const auto added_edge =
                                    values::borrowed(inserted.Edge()).transform([source](const ON_SubDEdge& held) { return added_change(component_record(held.ComponentIndex()), source); });
                                return Edit_report{
                                    .changes = std::views::concat(std::views::single(updated_change(source, source)), vertex, added_edge) | std::ranges::to<std::vector>()
                                };
                            };
                            return report ? build_report() : Edit_report{};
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
                        const auto build_report = [&] {
                            return Edit_report{
                                .changes = values::borrowed(spun.Edge())
                                               .transform([source](const ON_SubDEdge& held) { return updated_change(source, component_record(held.ComponentIndex())); })
                                               | std::ranges::to<std::vector>()
                            };
                        };
                        return report ? build_report() : Edit_report{};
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
                            const auto build_report = [&] {
                                const auto added_edge =
                                    values::borrowed(inserted.Edge()).transform([source](const ON_SubDEdge& held) { return added_change(component_record(held.ComponentIndex()), source); });
                                const auto distinct_face = [original_id](const ON_SubDFace& held) { return held.m_id != original_id ? std::optional<const ON_SubDFace&>{held} : std::nullopt; };
                                const auto added_face = values::borrowed(inserted.RelativeFace(1))
                                                            .and_then(distinct_face)
                                                            .or_else([&] { return values::borrowed(inserted.RelativeFace(0)).and_then(distinct_face); })
                                                            .transform([source](const ON_SubDFace& held) { return added_change(component_record(held.ComponentIndex()), source); });
                                return Edit_report{
                                    .changes = std::views::concat(std::views::single(updated_change(source, source)), added_edge, added_face) | std::ranges::to<std::vector>()
                                };
                            };
                            return report ? build_report() : Edit_report{};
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
                            const auto build_report = [&] {
                                const std::array head{updated_change(source, source), added_change(component_record(hub->ComponentIndex()), source)};
                                auto spokes = std::views::indices(hub->EdgeCount())
                                              | std::views::transform([hub](unsigned index) { return values::borrowed(hub->Edge(index)); })
                                              | std::views::join
                                              | std::views::transform([source](const ON_SubDEdge& spoke) { return added_change(component_record(spoke.ComponentIndex()), source); });
                                auto triangles = std::views::indices(hub->FaceCount())
                                                 | std::views::transform([hub](unsigned index) { return values::borrowed(hub->Face(index)); })
                                                 | std::views::join
                                                 | std::views::filter([original_id](const ON_SubDFace& triangle) { return triangle.m_id != original_id; })
                                                 | std::views::transform([source](const ON_SubDFace& triangle) { return added_change(component_record(triangle.ComponentIndex()), source); });
                                return Edit_report{.changes = std::views::concat(head, std::move(spokes), std::move(triangles)) | std::ranges::to<std::vector>()};
                            };
                            return report ? build_report() : Edit_report{};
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
                        const auto build_report = [&] {
                            return Edit_report{
                                .changes = values::borrowed(merged.Edge())
                                               .transform([first, second](const ON_SubDEdge& held) {
                                                   const auto target = component_record(held.ComponentIndex());
                                                   return std::array{updated_change(first, target), updated_change(second, target)};
                                               })
                                               | std::views::join
                                               | std::ranges::to<std::vector>()
                            };
                        };
                        return report ? build_report() : Edit_report{};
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
            subd.GetMarkedComponents(true, ON__UINT8{0}, true, true, true, components);
            return components | std::views::transform(&ON_SubDComponentPtr::ComponentIndex) | std::ranges::to<std::vector>();
        }();
        const auto restore = boost::scope::scope_exit{[&] noexcept {
            values::contain([&] {
                subd.ClearComponentMarks();
                auto surviving = marked
                                 | std::views::transform([&subd](const ON_COMPONENT_INDEX& id) {
                                       const auto component = subd.ComponentPtrFromComponentIndex(id);
                                       return component.IsNotNull() ? std::optional{component} : std::nullopt;
                                   })
                                 | std::views::join;
                std::ranges::for_each(surviving, [](ON_SubDComponentPtr component) static { component.SetMark(true); });
            });
        }};
        return perform_edit(subd, request, selected, report);
    });
}

// --- [SYMMETRY]

auto symmetry_state_of(const ON_SubD& subd) -> std::expected<rhino_subd_symmetry_state, values::Rhino_error> {
    const std::scoped_lock serialized{subd_lock_for(subd)};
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
    const std::scoped_lock serialized{subd_lock_for(subd)};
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
    const std::scoped_lock serialized{subd_lock_for(subd)};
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
