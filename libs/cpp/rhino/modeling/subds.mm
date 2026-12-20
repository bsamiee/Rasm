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
#include <thread>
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
    std::optional<unsigned> affected{};

    auto append(rhino_subd_change change) -> void {
        const auto kind = change.paired ? rhino_subd_correspondence_kind_exact : rhino_subd_correspondence_kind_unknown;
        correspondence = changes.empty() || correspondence == kind ? kind : rhino_subd_correspondence_kind_partial;
        changes.push_back(change);
    }
};

struct Component_set {
    ankerl::unordered_dense::set<std::uint64_t> keys{};

    auto include(const auto& component) -> void { keys.emplace(std::bit_cast<std::uint64_t>(component.ComponentIndex())); }

    template <typename Component>
    auto discover(const Component& component [[clang::lifetimebound]]) -> std::optional<const Component&> {
        return keys.emplace(std::bit_cast<std::uint64_t>(component.ComponentIndex())).second ? std::optional<const Component&>{component} : std::nullopt;
    }

    auto contains(const auto& component) const -> bool { return keys.contains(std::bit_cast<std::uint64_t>(component.ComponentIndex())); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SERIALIZATION]

auto subd_lock_for(const ON_SubD& subd) -> std::mutex& {
    [[clang::no_destroy]] static std::vector<std::mutex> locks(std::max(1U, std::thread::hardware_concurrency()));
    return locks[subd.RuntimeSerialNumber() % locks.size()];
}

// --- [COMPONENTS]

auto component_record(const ON_COMPONENT_INDEX& index) noexcept -> rhino_component_index { return std::bit_cast<rhino_component_index>(index); }

constexpr auto change_of(rhino_component_index target, std::optional<rhino_component_index> source = std::nullopt, bool added = true) noexcept -> rhino_subd_change {
    return {.source = source.value_or(rhino_component_index{}), .target = target, .added = added, .paired = source.has_value(), .reserved = {}};
}

auto component_count(const ON_SubD& subd) -> std::size_t { return std::size_t{subd.VertexCount()} + subd.EdgeCount() + subd.FaceCount(); }

auto visit_components(const ON_SubD& subd, std::invocable<ON_SubDComponentPtr> auto visit) -> void {
    ON_SubDComponentIterator cursor{subd};
    cursor.FirstComponent();
    std::ranges::for_each(std::views::indices(component_count(subd)), [&](std::size_t) { std::invoke(visit, ++cursor); });
}

auto components_of(const ON_SubD& subd) -> Component_set {
    Component_set existing;
    existing.keys.reserve(component_count(subd));
    visit_components(subd, [&](ON_SubDComponentPtr component) { existing.include(component); });
    return existing;
}

auto additions(const ON_SubD& subd, const Component_set& before, bool symmetry) -> Edit_report {
    Edit_report report{.correspondence = symmetry ? rhino_subd_correspondence_kind_exact : rhino_subd_correspondence_kind_unknown};
    const auto origin = [&](ON_SubDComponentPtr component) -> std::optional<rhino_component_index> {
        const auto primary = subd.SymmetrySetPrimaryMotif(component);
        return primary.IsNotNull() && before.contains(primary) ? std::optional{component_record(primary.ComponentIndex())} : std::nullopt;
    };
    const auto difference = [&](ON_SubDComponentPtr component) -> std::optional<rhino_subd_change> {
        return before.contains(component) ? std::nullopt : std::optional{change_of(component_record(component.ComponentIndex()), symmetry ? origin(component) : std::nullopt)};
    };
    visit_components(subd, [&](ON_SubDComponentPtr component) { std::ranges::for_each(difference(component), std::bind_front(&Edit_report::append, std::ref(report))); });
    return report;
}

auto faces_of(const auto& component [[clang::lifetimebound]]) {
    return std::views::indices(component.FaceCount()) | std::views::transform([&component](unsigned index) { return values::borrowed(component.Face(index)); }) | std::views::join;
}

auto vertices_of(const ON_SubDEdge& edge [[clang::lifetimebound]]) {
    return std::span{edge.m_vertex} | std::views::transform([](const ON_SubDVertex* vertex) static { return values::borrowed(vertex); }) | std::views::join;
}

auto boundary_of(const auto& edges) -> Component_set {
    Component_set boundary;
    std::ranges::for_each(edges, [&](const auto& item) {
        const auto& edge = *item.Edge();
        boundary.include(edge);
        std::ranges::for_each(vertices_of(edge), [&](const ON_SubDVertex& vertex) { boundary.include(vertex); });
    });
    return boundary;
}

// --- [PATCHES]

auto patch_report(const ON_SubD& subd, const auto& boundary) -> Edit_report {
    Edit_report report;
    auto seen = boundary_of(boundary);
    std::ranges::for_each(boundary, [&](ON_SubDEdgePtr edge) {
        const auto source = component_record(edge.Edge()->ComponentIndex());
        std::ranges::for_each(faces_of(*edge.Edge()) | std::views::filter(&ON_SubDFace::Mark),
            [&](const ON_SubDFace& face) { report.append(change_of(component_record(face.ComponentIndex()), source, seen.discover(face).has_value())); });
    });
    const auto add = [&](const auto& item) { std::ranges::for_each(seen.discover(item), [&](const auto& fresh) { report.append(change_of(component_record(fresh.ComponentIndex()))); }); };
    ON_SimpleArray<ON_SubDComponentPtr> patches;
    subd.GetMarkedComponents(true, ON__UINT8{0}, false, false, true, patches);
    std::ranges::for_each(patches, [&](ON_SubDComponentPtr patch) {
        const auto& face = *patch.Face();
        add(face);
        std::ranges::for_each(std::views::indices(face.EdgeCount()), [&](unsigned index) {
            std::ranges::for_each(values::borrowed(face.Edge(index)), add);
            std::ranges::for_each(values::borrowed(face.Vertex(index)), add);
        });
    });
    return report;
}

auto separate_report(const ON_SimpleArray<ON_SubDComponentPtrPair>& separated, const Component_set& original) -> Edit_report {
    Edit_report report;
    Component_set added;
    const auto vertices = [&](const ON_SubDEdge& edge, const ON_SubDEdge& peer) {
        const auto origin = [&](const ON_SubDVertex& vertex) -> std::optional<rhino_component_index> {
            const auto point = vertex.ControlNetPoint();
            const bool start = peer.ControlNetPoint(0U) == point;
            const bool end = peer.ControlNetPoint(1U) == point;
            const auto candidate = values::borrowed(peer.Vertex(start ? 0U : 1U));
            return start != end && candidate && original.contains(*candidate) ? std::optional{component_record(candidate->ComponentIndex())} : std::nullopt;
        };
        std::ranges::for_each(vertices_of(edge) | std::views::filter([&](const ON_SubDVertex& vertex) { return !original.contains(vertex); }), [&](const ON_SubDVertex& vertex) {
            std::ranges::for_each(added.discover(vertex), [&](const ON_SubDVertex& fresh) { report.append(change_of(component_record(fresh.ComponentIndex()), origin(fresh))); });
        });
    };
    std::ranges::for_each(separated, [&](const ON_SubDComponentPtrPair& pair) {
        const auto& first = *pair.First().Edge();
        const auto& second = *pair.Second().Edge();
        report.append(change_of(component_record(second.ComponentIndex()), component_record(first.ComponentIndex()), added.discover(second).has_value()));
        vertices(first, second);
        vertices(second, first);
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
    return values::require(
        !components.empty() && std::ranges::all_of(components, [](ON_SubDComponentPtr component) static { return component.EdgePtr().IsNotNull(); }), values::Rhino_error::mismatched)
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
auto on_plane(ON_SubD& subd, const rhino_subd_planar& planar) -> std::expected<unsigned, values::Rhino_error> {
    return values::build_from(
        [&](const ON_Plane& plane, double distance) { return std::invoke(Edit, subd, plane.plane_equation, distance); }, values::plane_of(planar.plane), values::positive(planar.distance));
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
            .transform([&] { args.variable ? params.SetVariableOffset(offsets) : params.SetConstantOffset(offsets[0]); })
            .and_then([&] { return values::require(subd.ExpandEdges(edges, params), values::Rhino_error::declined); });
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
    const auto accepted = [](bool changed) static { return values::require(changed, values::Rhino_error::declined); };
    const auto complete = [&](auto outcome, auto describe, rhino_subd_correspondence_kind fallback = rhino_subd_correspondence_kind_exact) {
        return outcome.transform([&] { return report ? describe() : Edit_report{.correspondence = fallback}; });
    };
    const auto counted = [&](unsigned count, auto describe, rhino_subd_correspondence_kind fallback = rhino_subd_correspondence_kind_exact) {
        return complete(accepted(count > 0U), describe, fallback).transform([count](Edit_report outcome) {
            outcome.affected = count;
            return outcome;
        });
    };
    const auto track = [&](auto change, bool symmetry = false) {
        const auto before = report ? components_of(subd) : Component_set{};
        return complete(change(), [&] { return additions(subd, before, symmetry); }, symmetry ? rhino_subd_correspondence_kind_exact : rhino_subd_correspondence_kind_unknown);
    };
    const auto split = [&](rhino_component_index source, auto outcome, auto targets) {
        return complete(outcome, [&] {
            const auto added = [source](const auto& part) { return change_of(component_record(part.ComponentIndex()), source); };
            return Edit_report{.changes = std::views::concat(std::views::single(change_of(source, source, false)), targets(added)) | std::ranges::to<std::vector>()};
        });
    };
    const auto unpaired = [] static { return Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown}; };
    const auto chains = [&](std::size_t count, std::uint8_t tag, auto join) {
        const auto apply = [&](const ON_SimpleArray<ON_SubDEdgePtr>& first, const ON_SimpleArray<ON_SubDEdgePtr>& second, ON_SubDEdgeTag edge_tag) {
            const auto left = first | std::views::transform(&ON_SubDEdgePtr::EdgeId) | std::ranges::to<ankerl::unordered_dense::set<unsigned>>();
            return values::require(std::ranges::none_of(second, [&](ON_SubDEdgePtr edge) { return left.contains(edge.EdgeId()); }), values::Rhino_error::invalid)
                .and_then([&] { return std::invoke(join, first, second, edge_tag); });
        };
        return values::require(count > 0U && count <= rows.size() && rows.size() - count == count, values::Rhino_error::mismatched)
            .and_then([&] { return values::require(std::ranges::all_of(rows, boundary_edge), values::Rhino_error::invalid); })
            .and_then([&] { return values::build_from(apply, edges_of(rows.first(count)), edges_of(rows.subspan(count)), values::enumerator_of(static_cast<ON_SubDEdgeTag>(tag))); });
    };
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_patch>) {
                return values::build_from(
                    [&](const ON_SimpleArray<ON_SubDEdgePtr>& edges, ON_SubD::PatchStyle style, ON_SubDEdgeTag tag) {
                        return values::require(style != ON_SubD::PatchStyle::Unset && std::ranges::all_of(rows, boundary_edge), values::Rhino_error::invalid).and_then([&] {
                            subd.ClearFaceMarks();
                            return counted(subd.AutoMultiPatch(style, tag, edges, report), [&] { return patch_report(subd, edges); });
                        });
                    },
                    edges_of(rows),
                    values::enumerator_of(static_cast<ON_SubD::PatchStyle>(params.patch.style)),
                    values::enumerator_of(static_cast<ON_SubDEdgeTag>(params.patch.edge_tag)));
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_weld>) {
                const auto& [count, location, tag, _] = params.join;
                const auto weld = [&](const ON_SimpleArray<ON_SubDEdgePtr>& first, const ON_SimpleArray<ON_SubDEdgePtr>& second, ON_SubDEdgeTag edge_tag) {
                    const auto paired = [&] {
                        return std::views::zip_transform(
                                   [](ON_SubDEdgePtr retained, ON_SubDEdgePtr removed) static {
                                       const auto target = component_record(retained.Edge()->ComponentIndex());
                                       return std::array{change_of(target, target, false), change_of(target, component_record(removed.Edge()->ComponentIndex()), false)};
                                   },
                                   first,
                                   second)
                               | std::views::join
                               | std::ranges::to<std::vector>();
                    };
                    auto changes = report ? paired() : std::vector<rhino_subd_change>{};
                    const auto combined = subd.CombineBoundaryEdgeChains(first, second, location, edge_tag);
                    return counted(combined, [&] { return combined == count ? Edit_report{.changes = std::move(changes)} : unpaired(); });
                };
                return values::require(ON_Interval::ZeroToOne.Includes(location), values::Rhino_error::out_of_range).and_then([&] { return chains(count, tag, weld); });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_bridge>) {
                const auto& [count, tag, _] = params.bridge;
                return chains(count, tag, [&](const ON_SimpleArray<ON_SubDEdgePtr>& first, const ON_SimpleArray<ON_SubDEdgePtr>& second, ON_SubDEdgeTag edge_tag) {
                    return values::require(ON_SubDEdgeChain::IsValidEdgeChain(first, true) && ON_SubDEdgeChain::IsValidEdgeChain(second, true), values::Rhino_error::invalid)
                        .and_then([&] {
                            subd.ClearFaceMarks();
                            return counted(subd.AutoBridge(edge_tag, first.Array(), second.Array(), first.UnsignedCount(), report),
                                [&] { return patch_report(subd, std::views::concat(first, second)); });
                        });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_extrude>) {
                const auto& [transform, boundary_edges, permit_non_manifold, _] = params.extrusion;
                return values::require(!rows.empty(), values::Rhino_error::invalid).and_then([&] { return values::check(std::bit_cast<ON_Xform>(transform)); }).and_then([&](const ON_Xform& by) {
                    const auto before = report ? components_of(subd) : Component_set{};
                    return counted(
                        subd.ExtrudeComponents(by, rows.data(), rows.size(), boundary_edges, permit_non_manifold),
                        [&] { return additions(subd, before, false); },
                        rhino_subd_correspondence_kind_unknown);
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_expand>) {
                return edges_of(rows).and_then([&](const ON_SimpleArray<ON_SubDEdgePtr>& edges) { return track([&] { return expand_edges(subd, edges, params.expansion); }); });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_separate>) {
                const auto interior = [](ON_SubDComponentPtr row) static { return values::borrowed(row.Edge()).transform(&ON_SubDEdge::FaceCount).value_or(0U) == 2U; };
                return values::require(!rows.empty() && std::ranges::all_of(rows, interior), values::Rhino_error::invalid)
                    .and_then([&] { return values::simple_array_of(rows); })
                    .and_then([&](const ON_SimpleArray<ON_SubDComponentPtr>& edges) {
                        const auto original = report ? boundary_of(edges) : Component_set{};
                        ON_SimpleArray<ON_SubDComponentPtrPair> separated;
                        return counted(subd.SeparateInteriorEdges(edges, report ? &separated : nullptr), [&] { return separate_report(separated, original); });
                    });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_merge>) {
                const auto& [distance, aspect, angle, boundaries, crease, smooth, _] = params.merge;
                return values::require(ON_IsValid(distance) && distance >= 0.0 && ON_IsValid(aspect) && aspect >= 0.0 && ON_Interval{0.0, ON_HALFPI}.Includes(angle), values::Rhino_error::out_of_range)
                    .and_then([&] {
                        const auto merged = subd.MergeColinearEdges(boundaries, crease, smooth, distance, aspect, std::sin(angle));
                        return accepted(merged > 0U).transform([merged] { return Edit_report{.correspondence = rhino_subd_correspondence_kind_unknown, .affected = merged}; });
                    });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_split_edge>) {
                return values::build_from(
                    [&](ON_3dPoint at, ON_SubDEdgePtr edge) {
                        const auto source = component_record(edge.Edge()->ComponentIndex());
                        const auto inserted = subd.SplitEdge(edge, at, 1U);
                        const auto outcome = accepted(inserted.IsNotNull()).transform([&] { subd.UpdateEdgeSectorCoefficients(true); });
                        return split(source, outcome, [&](auto added) {
                            return std::views::concat(values::borrowed(inserted.RelativeVertex(0)).transform(added), values::borrowed(inserted.Edge()).transform(added));
                        });
                    },
                    placed(params.point),
                    single_edge(rows));
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_spin_edge>) {
                return single_edge(rows).and_then([&](ON_SubDEdgePtr edge) {
                    const auto source = component_record(edge.Edge()->ComponentIndex());
                    const auto spun = subd.SpinEdge(edge, params.clockwise);
                    return complete(accepted(spun.IsNotNull()), [&] { return Edit_report{.changes = {change_of(component_record(spun.Edge()->ComponentIndex()), source, false)}}; });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_split_face>) {
                return single_face(rows).and_then([&](ON_SubDFace& face) {
                    const auto [from, to] = params.split_face;
                    return values::require(from < face.EdgeCount() && to < face.EdgeCount() && from != to, values::Rhino_error::out_of_range).and_then([&] {
                        const auto source = component_record(face.ComponentIndex());
                        const auto inserted = subd.SplitFace(&face, from, to, 1U);
                        return split(source, accepted(inserted.IsNotNull()), [&](auto added) {
                            return std::views::concat(values::borrowed(inserted.Edge()).transform(added), values::borrowed(inserted.NeighborFace(&face, false)).transform(added));
                        });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_symmetry>) {
                return symmetry_of(params.symmetry).and_then([&](const ON_Symmetry& symmetry) {
                    return values::require(symmetry.IsSet(), values::Rhino_error::invalid).and_then([&] { return track([&] { return accepted(subd.MakeSymmetric(symmetry)); }, true); });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_follow_symmetry>) {
                return values::require(std::ranges::all_of(rows, [](ON_SubDComponentPtr row) static { return row.Vertex() != nullptr; }), values::Rhino_error::invalid)
                    .and_then([&] { return values::simple_array_of(rows, &ON_SubDComponentPtr::ComponentId); })
                    .and_then([&](const ON_SimpleArray<unsigned int>& vertices) { return track([&] { return accepted(subd.UpdateSymmetry(vertices, params.permit_topology_change)); }, true); });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_fan_face>) {
                return values::build_from(
                    [&](ON_3dPoint at, ON_SubDFace& face) {
                        const auto source = component_record(face.ComponentIndex());
                        const auto* const hub = subd.ReplaceFaceWithTriangleFan(&face, at, false);
                        return complete(accepted(hub != nullptr), [&] {
                            const auto added = [source](const auto& item) { return change_of(component_record(item.ComponentIndex()), source); };
                            const std::array head{change_of(source, source, false), added(*hub)};
                            auto spokes = std::views::indices(hub->EdgeCount())
                                          | std::views::transform([hub](unsigned index) { return values::borrowed(hub->Edge(index)); })
                                          | std::views::join
                                          | std::views::transform(added);
                            auto triangles =
                                faces_of(*hub) | std::views::filter([source](const ON_SubDFace& triangle) { return triangle.ComponentIndex().m_index != source.index; }) | std::views::transform(added);
                            return Edit_report{.changes = std::views::concat(head, std::move(spokes), std::move(triangles)) | std::ranges::to<std::vector>()};
                        });
                    },
                    placed(params.point),
                    single_face(rows));
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_merge_consecutive>) {
                return values::require(rows.size() == 2U, values::Rhino_error::invalid).and_then([&] { return edges_of(rows); }).and_then([&](const ON_SimpleArray<ON_SubDEdgePtr>& edges) {
                    const auto first = component_record(edges[0].Edge()->ComponentIndex());
                    const auto second = component_record(edges[1].Edge()->ComponentIndex());
                    const auto merged = subd.MergeConsecutiveEdges(edges[0], edges[1]);
                    return complete(accepted(merged.IsNotNull()), [&] {
                        const auto target = component_record(merged.Edge()->ComponentIndex());
                        return Edit_report{.changes = {change_of(target, first, false), change_of(target, second, false)}};
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_cull_degenerate>) -> std::expected<Edit_report, values::Rhino_error> {
                subd.RemoveZeroLengthEdges();
                return unpaired();
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_remove_creases>) -> std::expected<Edit_report, values::Rhino_error> {
                subd.RemoveAllCreases();
                return Edit_report{};
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_project_to_plane>) {
                return on_plane<&ON_SubD::ProjectVerticesToPlane>(subd, params.planar).transform([](unsigned projected) static { return Edit_report{.affected = projected}; });
            },
            [&](magic_enum::enum_constant<rhino_subd_edit_kind_delete_on_plane>) {
                return on_plane<&ON_SubD::DeleteFacesOnPlane>(subd, params.planar).transform([](unsigned deleted) static {
                    return Edit_report{.correspondence = deleted > 0U ? rhino_subd_correspondence_kind_unknown : rhino_subd_correspondence_kind_exact, .affected = deleted};
                });
            }
        });
}

auto edit_topology(ON_SubD& subd, const rhino_subd_edit& request, std::span<const rhino_subd_component> rows, bool report) -> std::expected<Edit_report, values::Rhino_error> {
    const std::scoped_lock serialized{subd_lock_for(subd)};
    return values::traverse(rows, [&](rhino_subd_component row) { return component_of(subd, row); }).and_then([&](const std::vector<ON_SubDComponentPtr>& selected) {
        ON_SimpleArray<ON_SubDComponentPtr> components;
        subd.GetMarkedComponents(true, ON__UINT8{0}, true, true, true, components);
        const auto marked = components | std::views::transform(&ON_SubDComponentPtr::ComponentIndex) | std::ranges::to<std::vector>();
        components.SetCount(0);
        const auto restore = boost::scope::scope_exit{[&] noexcept {
            values::contain([&] {
                subd.ClearEvaluationCache();
                subd.ClearComponentMarks();
                subd.ComponentPtrFromComponentIndex(marked.data(), marked.size(), components);
                std::ranges::for_each(components, [](ON_SubDComponentPtr component) static { component.SetMark(true); });
            });
        }};
        return perform_edit(subd, request, selected, report);
    });
}

auto apply_edit(std::optional<ON_Object&> staged, std::optional<const rhino_subd_edit&> edit, rhino_rows rows, std::optional<rhino_subd_correspondence_kind&> kind, auto publish) noexcept
    -> rhino_status {
    return values::boundary(
        [&, receiver = values::receiver_of(rows)](ON_Object& lent, const rhino_subd_edit& request) {
            std::ranges::for_each(kind, [](rhino_subd_correspondence_kind& out) static noexcept { out = rhino_subd_correspondence_kind_unknown; });
            return values::build_from([&](ON_SubD& subd, std::span<const rhino_subd_component> selected) { return edit_topology(subd, request, selected, receiver.has_value() || kind.has_value()); },
                values::present(ON_SubD::Cast(&lent), values::Rhino_error::mismatched),
                values::elements_of(request.components, request.count))
                .transform([&](const Edit_report& report) {
                    std::ranges::for_each(kind, [&](rhino_subd_correspondence_kind& out) { out = report.correspondence; });
                    std::ranges::for_each(receiver, [&](const rhino_rows& held) { publish(held, report.changes); });
                });
        },
        staged,
        edit);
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
        return listed | std::views::transform(component_record) | std::ranges::to<std::vector>();
    });
}

// --- [PREVIEWS]

auto show_subd(const CRhinoSubDObject& target, std::optional<std::reference_wrapper<const ON_SubD>> geometry) -> void {
    const auto preview = geometry.transform([](const ON_SubD& subd) static {
        const std::scoped_lock serialized{subd_lock_for(subd)};
        ON_SubDRef held;
        held.CopySubD(subd);
        return held;
    });
    preview ? target.SetDynamicDisplayForExperts(*preview) : target.ClearDynamicDisplayForExperts();
}

// --- [PATCHES]

auto read_patches(const ON_SubD& subd, ON_SubD::NurbsSurfaceType kind, auto publish) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_SubDFaceRegionAndNurbs> patches;
    const auto discard = boost::scope::scope_exit{[&patches] { std::ranges::for_each(patches, std::default_delete<ON_NurbsSurface>{}, &ON_SubDFaceRegionAndNurbs::m_nurbs_surface); }};
    const auto enumerate = [&] {
        const std::scoped_lock serialized{subd_lock_for(subd)};
        return subd.GetSurfaceNurbs(kind, patches);
    };
    const auto count = enumerate();
    return values::require(count == patches.UnsignedCount() && std::ranges::all_of(patches, &ON_SubDFaceRegionAndNurbs::m_nurbs_surface), values::Rhino_error::failed).and_then([&] {
        return publish(patches);
    });
}

auto publish_patches(ON_SimpleArray<ON_SubDFaceRegionAndNurbs>& patches, ON_SimpleArray<int>& regions, ON_SimpleArray<ON_Geometry*>& surfaces) -> std::expected<void, values::Rhino_error> {
    const auto count = patches.UnsignedCount();
    constexpr auto stride = 2U + ON_SubDComponentRegionIndex::IndexCapacity;
    const auto valid_patch = [](const ON_SubDFaceRegionAndNurbs& patch) { return patch.m_face_region.m_face_region.SubdivisionCount() <= ON_SubDComponentRegionIndex::IndexCapacity; };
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

auto patch_regions(ON_SimpleArray<ON_SubDFaceRegionAndNurbs>& patches, const rhino_owned_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const auto region = [](const ON_SubDComponentRegion& source) static {
        const auto depth = source.SubdivisionCount();
        const auto count = std::min(depth, static_cast<unsigned short>(ON_SubDComponentRegionIndex::IndexCapacity));
        return rhino_subd_region{
            .subdivisions = count > 0U ? std::span{source.m_region_index.m_index}.data() : nullptr,
            .component = source.m_level0_component_id,
            .depth = depth,
            .subdivision_count = count,
            .reversed = source.m_level0_component.ComponentDirection() != 0U,
            .transient = source.IsTransientId(),
            .reserved = {}
        };
    };
    const auto sample = [&](const ON_SubDFaceRegionAndNurbs& patch) {
        const auto& face = patch.m_face_region;
        rhino_subd_patch_region row{.face = region(face.m_face_region), .edges = {}, .vertices = {}};
        std::ranges::transform(face.m_edge_region, std::ranges::begin(row.edges), region);
        std::ranges::copy(face.m_vertex_id, std::ranges::begin(row.vertices));
        return row;
    };
    auto rows = patches | std::views::transform(sample) | std::ranges::to<std::vector>();
    std::vector<std::unique_ptr<ON_NurbsSurface>> copies;
    copies.reserve(rows.size());
    std::ranges::for_each(patches, [&](ON_SubDFaceRegionAndNurbs& patch) { copies.emplace_back(std::exchange(patch.m_nurbs_surface, nullptr)); });
    return values::deliver_owned(receiver, rows, std::span{copies});
}

auto patch_kind_of(std::uint8_t kind) -> std::expected<ON_SubD::NurbsSurfaceType, values::Rhino_error> {
    return values::enumerator_of(static_cast<ON_SubD::NurbsSurfaceType>(kind)).and_then([](ON_SubD::NurbsSurfaceType type) static {
        return values::require(type != ON_SubD::NurbsSurfaceType::Unset, values::Rhino_error::invalid).transform([type] { return type; });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDITS]

extern "C" rhino_status rhino_subd_edit_apply(void* staged, const rhino_subd_edit* edit, rhino_rows added) noexcept {
    return apply_edit(values::borrowed(static_cast<ON_Object*>(staged)), values::borrowed(edit), added, std::nullopt, [](const rhino_rows& receiver, const auto& changes) static {
        values::deliver(receiver, changes | std::views::filter(&rhino_subd_change::added) | std::views::transform(&rhino_subd_change::target) | std::ranges::to<std::vector>());
    });
}

extern "C" rhino_status rhino_subd_edit_apply_tracked(void* staged, const rhino_subd_edit* edit, rhino_rows changes, rhino_subd_correspondence_kind* _Nullable correspondence) noexcept {
    return apply_edit(values::borrowed(static_cast<ON_Object*>(staged)), values::borrowed(edit), changes, values::borrowed(correspondence), [](const rhino_rows& receiver, const auto& entries) static {
        values::deliver(receiver, entries);
    });
}

extern "C" rhino_status rhino_subd_edit_create(
    const void* subd, const rhino_subd_edit* edit, const rhino_rows* _Nullable changes, rhino_subd_edit_report* _Nullable report, void* _Nullable* _Nonnull result) noexcept {
    const auto diagnosis = values::borrowed(report);
    std::ranges::for_each(
        diagnosis, [](rhino_subd_edit_report& out) static { out = {.correspondence = rhino_subd_correspondence_kind_unknown, .affected = 0U, .has_affected_count = false, .reserved = {}}; });
    return values::boundary(
        values::borrowed(result),
        [=](const ON_SubD& source, const rhino_subd_edit& request) {
            const auto receiver = values::borrowed(changes).and_then([](const rhino_rows& rows) static { return values::receiver_of(rows); });
            return values::elements_of(request.components, request.count).and_then([&](std::span<const rhino_subd_component> selected) {
                const auto copy = [&] {
                    const std::scoped_lock serialized{subd_lock_for(source)};
                    return std::make_unique<ON_SubD>(source);
                };
                auto staged = copy();
                return edit_topology(*staged, request, selected, receiver.has_value() || diagnosis.has_value()).transform([&](const Edit_report& edited) {
                    std::ranges::for_each(receiver, [&](const rhino_rows& out) { values::deliver(out, edited.changes); });
                    std::ranges::for_each(diagnosis, [&](rhino_subd_edit_report& out) {
                        out = {.correspondence = edited.correspondence, .affected = edited.affected.value_or(0U), .has_affected_count = edited.affected.has_value(), .reserved = {}};
                    });
                    return std::move(staged);
                });
            });
        },
        values::borrowed(static_cast<const ON_Object*>(subd)).and_then([](const ON_Object& geometry) static { return values::borrowed(ON_SubD::Cast(&geometry)); }),
        values::borrowed(edit));
}

extern "C" rhino_status rhino_subd_preview_set(rhino_object object, const void* _Nullable staged) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] {
            return values::document_of(object.document).and_then([=](CRhinoDoc& doc) {
                return values::build_from(show_subd,
                    values::object_of(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoSubDObject>(found); }),
                    values::decode_optional(values::borrowed(static_cast<const ON_Object*>(staged)), [](const ON_Object& lent) static { return values::as<ON_SubD>(lent); }))
                    .transform([&doc] { doc.Regen(); });
            });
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
                    return read_patches(source, patch_kind, [&](ON_SimpleArray<ON_SubDFaceRegionAndNurbs>& patches) { return publish_patches(patches, addresses, geometry); });
                },
                values::as<ON_SubD>(subd),
                patch_kind_of(size));
        },
        values::borrowed(static_cast<ON_SimpleArray<int>*>(regions)),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

extern "C" rhino_status rhino_subd_patches_read_owned(const void* subd, uint8_t size, rhino_owned_rows patches) noexcept {
    return values::boundary(
        [=](const rhino_owned_rows& out) {
            return values::build_from([&](const ON_SubD& source, ON_SubD::NurbsSurfaceType kind) { return read_patches(source, kind, std::bind_back(patch_regions, std::cref(out))); },
                values::as<ON_SubD>(subd),
                patch_kind_of(size));
        },
        values::receiver_of(patches));
}

}
