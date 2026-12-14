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
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [COMPONENTS] ----------------------------------------------------------------------

auto component_of(const ON_SubD& subd, rasm_rhino_subd_component row) -> std::expected<ON_SubDComponentPtr, Refusal> {
    const auto index = ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(row.type), row.id};
    return require(index.IsSubDComponentIndex(), Refusal::invalid).and_then([&] -> std::expected<ON_SubDComponentPtr, Refusal> {
        const auto component = subd.ComponentPtrFromComponentIndex(index);
        return require(component.IsNotNull(), Refusal::out_of_range).transform([&] { return component.SetComponentDirection(row.reversed ? 1U : 0U); });
    });
}

auto edges_of(std::span<const ON_SubDComponentPtr> components) -> std::expected<ON_SimpleArray<ON_SubDEdgePtr>, Refusal> {
    return require(!components.empty() && std::ranges::all_of(components, [](ON_SubDComponentPtr component) { return component.EdgePtr().IsNotNull(); }), Refusal::mismatched).and_then([&] {
        return simple_array_of(components, &ON_SubDComponentPtr::EdgePtr);
    });
}

auto visit_components(const ON_SubD& subd, std::invocable<ON_COMPONENT_INDEX> auto visit) -> void {
    ON_SubDComponentIterator components{subd};
    const auto first = components.FirstComponent();
    const auto count = subd.VertexCount() + subd.EdgeCount() + subd.FaceCount();
    std::ranges::for_each(std::views::indices(count), [&](unsigned int index) {
        const auto component = index == 0U ? first : components.NextComponent();
        std::invoke(visit, component.ComponentIndex());
    });
}

constexpr auto component_key(ON_COMPONENT_INDEX index) -> std::uint64_t { return (std::uint64_t{static_cast<unsigned int>(index.m_type)} << 32U) | static_cast<unsigned int>(index.m_index); }

// --- [EDITS] ---------------------------------------------------------------------------

auto boundary_edge(ON_SubDComponentPtr component) -> bool {
    const auto* const edge = component.Edge();
    return edge != nullptr && edge->FaceCount() == 1U;
}

auto single_edge(std::span<const ON_SubDComponentPtr> rows) -> std::expected<ON_SubDEdgePtr, Refusal> {
    const auto edge = rows.size() == 1U ? rows.front().EdgePtr() : ON_SubDEdgePtr::Null;
    return require(edge.IsNotNull(), Refusal::invalid).transform([edge] { return edge; });
}

auto join_edges(std::span<const ON_SubDComponentPtr> rows,
    const rasm_rhino_subd_join& join,
    std::invocable<const ON_SimpleArray<ON_SubDEdgePtr>&, const ON_SimpleArray<ON_SubDEdgePtr>&, ON_SubDEdgeTag> auto connect) -> std::expected<void, Refusal> {
    return require(join.first_count != 0U && join.first_count <= rows.size() && rows.size() - join.first_count == join.first_count, Refusal::mismatched).and_then([&] {
        return build_from(
            [&](const ON_SimpleArray<ON_SubDEdgePtr>& first, const ON_SimpleArray<ON_SubDEdgePtr>& second, ON_SubDEdgeTag tag) {
                const auto left = first | std::views::transform(&ON_SubDEdgePtr::Edge) | std::ranges::to<ankerl::unordered_dense::set<const ON_SubDEdge*>>();
                const bool disjoint = std::ranges::none_of(second, [&](ON_SubDEdgePtr edge) { return left.contains(edge.Edge()); });
                return require(disjoint && std::ranges::all_of(rows, boundary_edge), Refusal::invalid).and_then([&] {
                    return require(std::invoke(connect, first, second, tag) > 0U, Refusal::declined);
                });
            },
            edges_of(rows.first(join.first_count)),
            edges_of(rows.subspan(join.first_count)),
            enumerator_of(static_cast<ON_SubDEdgeTag>(join.edge_tag)));
    });
}

auto expand_edges(ON_SubD& subd, const ON_SimpleArray<ON_SubDEdgePtr>& edges, const rasm_rhino_subd_expansion& args) -> std::expected<void, Refusal> {
    auto params = ON_SubDExpandEdgesParameters::Default;
    using enum ON_SubDExpandEdgesParameters::Style;
    const auto offsets = std::bit_cast<ON_Interval>(args.offsets);
    return enumerator_of(static_cast<ON_SubDExpandEdgesParameters::Style>(args.style)).and_then([&](auto style) {
        params.SetFaceStyle(style);
        params.SetFaceColor(args.has_color ? color_of(args.face_color) : ON_Color::UnsetColor);
        return require(style != Unset && (!params.IsHalfFaceStyle() || ON_SubDExpandEdgesParameters::IsValidForHalfOffset(edges))
                           && (args.variable ? ON_SubDExpandEdgesParameters::IsValidVariableOffset(offsets) && ON_SubDExpandEdgesParameters::IsValidForVariableOffset(edges)
                                             : ON_SubDExpandEdgesParameters::IsValidConstantOffset(offsets[0])),
            Refusal::out_of_range)
            .and_then([&] {
                args.variable ? params.SetVariableOffset(offsets) : params.SetConstantOffset(offsets[0]);
                return require(subd.ExpandEdges(edges, params), Refusal::declined);
            });
    });
}

constexpr Correspondence symmetries{
    Row{
        .encoded = rasm_rhino_subd_symmetry_kind_reflect,
        .decoded = +[](const rasm_rhino_subd_symmetry& args, ON_Symmetry::Coordinates coordinates) static -> std::expected<ON_Symmetry, Refusal> {
            return plane_of(args.mirror).transform([&](const ON_Plane& plane) { return ON_Symmetry::CreateReflectSymmetry(plane.plane_equation, coordinates); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_symmetry_kind_rotate,
        .decoded = +[](const rasm_rhino_subd_symmetry& args, ON_Symmetry::Coordinates coordinates) static -> std::expected<ON_Symmetry, Refusal> {
            return line_of(args.axis).transform([&](ON_Line axis) { return ON_Symmetry::CreateRotateSymmetry(axis, args.rotations, coordinates); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_symmetry_kind_reflect_and_rotate,
        .decoded = +[](const rasm_rhino_subd_symmetry& args, ON_Symmetry::Coordinates coordinates) static -> std::expected<ON_Symmetry, Refusal> {
            return build_from([&](const ON_Plane& plane, ON_Line axis) { return ON_Symmetry::CreateReflectAndRotateSymmetry(plane.plane_equation, axis, args.rotations, coordinates); },
                plane_of(args.mirror),
                line_of(args.axis));
        },
    },
};

static_assert(symmetries.rows.size() == magic_enum::enum_count<rasm_rhino_subd_symmetry_kind>());

constexpr Correspondence edits{
    Row{
        .encoded = rasm_rhino_subd_edit_kind_patch,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return build_from(
                [&](const ON_SimpleArray<ON_SubDEdgePtr>& edges, ON_SubD::PatchStyle style, ON_SubDEdgeTag tag) {
                    return require(style != ON_SubD::PatchStyle::Unset && std::ranges::all_of(rows, boundary_edge), Refusal::invalid).and_then([&] {
                        return require(subd.AutoMultiPatch(style, tag, edges, false) > 0, Refusal::declined);
                    });
                },
                edges_of(rows),
                enumerator_of(static_cast<ON_SubD::PatchStyle>(params.patch.style)),
                enumerator_of(static_cast<ON_SubDEdgeTag>(params.patch.edge_tag)));
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_bridge,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return join_edges(
                rows, params.join, [&](const auto& first, const auto& second, ON_SubDEdgeTag tag) { return subd.AutoBridge(tag, first.Array(), second.Array(), first.UnsignedCount(), false); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_weld,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            const auto location = params.join.weld_location;
            return require(location >= 0.0 && location <= 1.0, Refusal::out_of_range).and_then([&] {
                return join_edges(rows, params.join, [&](const auto& first, const auto& second, ON_SubDEdgeTag tag) { return subd.CombineBoundaryEdgeChains(first, second, location, tag); });
            });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_extrude,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            const auto& [transform, boundary_edges, permit_non_manifold, _] = params.extrusion;
            return require(!rows.empty(), Refusal::invalid).and_then([&] { return check(std::bit_cast<ON_Xform>(transform)); }).and_then([&](const ON_Xform& by) {
                return require(subd.ExtrudeComponents(by, rows.data(), rows.size(), boundary_edges, permit_non_manifold) > 0, Refusal::declined);
            });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_expand,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return edges_of(rows).and_then([&](const ON_SimpleArray<ON_SubDEdgePtr>& edges) { return expand_edges(subd, edges, params.expansion); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_separate,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters&, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return require(!rows.empty() && std::ranges::all_of(rows, [](ON_SubDComponentPtr row) static { return row.Edge() != nullptr && row.Edge()->FaceCount() == 2U; }), Refusal::invalid)
                .and_then([&] { return simple_array_of(rows); })
                .and_then([&](const ON_SimpleArray<ON_SubDComponentPtr>& edges) { return require(subd.SeparateInteriorEdges(edges, nullptr) > 0, Refusal::declined); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_merge,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr>) static -> std::expected<void, Refusal> {
            const auto& [distance, aspect, angle, boundaries, crease, smooth, _] = params.merge;
            return require(ON_IS_VALID(distance) && distance >= 0.0 && ON_IS_VALID(aspect) && aspect >= 0.0 && angle >= 0.0 && angle <= (ON_PI / 2.0), Refusal::out_of_range).and_then([&] {
                return require(subd.MergeColinearEdges(boundaries, crease, smooth, distance, aspect, std::sin(angle)) > 0, Refusal::declined);
            });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_split_edge,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            const auto at = std::bit_cast<ON_3dPoint>(params.split_point);
            return require(at.IsValid() || at == ON_3dPoint::UnsetPoint, Refusal::invalid).and_then([&] { return single_edge(rows); }).and_then([&](ON_SubDEdgePtr edge) {
                return require(subd.SplitEdge(edge, at, 1U).IsNotNull(), Refusal::declined);
            });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_spin_edge,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return single_edge(rows).and_then([&](ON_SubDEdgePtr edge) { return require(subd.SpinEdge(edge, params.clockwise).IsNotNull(), Refusal::declined); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_split_face,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return present(rows.size() == 1U ? rows.front().Face() : nullptr, Refusal::invalid).and_then([&](ON_SubDFace& face) {
                const auto [from, to] = params.split_face;
                return require(from < face.EdgeCount() && to < face.EdgeCount() && from != to, Refusal::out_of_range).and_then([&] {
                    return require(subd.SplitFace(&face, from, to) != nullptr, Refusal::declined);
                });
            });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_symmetry,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr>) static -> std::expected<void, Refusal> {
            const auto& args = params.symmetry;
            return symmetries.decode(args.kind)
                .and_then([&](auto make) { return make(args, args.world ? ON_Symmetry::Coordinates::World : ON_Symmetry::Coordinates::Object); })
                .and_then([&](const ON_Symmetry& symmetry) { return require(symmetry.IsSet(), Refusal::invalid).and_then([&] { return require(subd.MakeSymmetric(symmetry), Refusal::declined); }); });
        },
    },
    Row{
        .encoded = rasm_rhino_subd_edit_kind_follow_symmetry,
        .decoded = +[](ON_SubD& subd, const rasm_rhino_subd_edit_parameters& params, std::span<const ON_SubDComponentPtr> rows) static -> std::expected<void, Refusal> {
            return require(std::ranges::all_of(rows, [](ON_SubDComponentPtr row) static { return row.Vertex() != nullptr; }), Refusal::invalid)
                .and_then([&] { return simple_array_of(rows, &ON_SubDComponentPtr::ComponentId); })
                .and_then([&](const ON_SimpleArray<unsigned int>& vertices) { return require(subd.UpdateSymmetry(vertices, params.permit_topology_change), Refusal::declined); });
        },
    },
};

static_assert(edits.rows.size() == magic_enum::enum_count<rasm_rhino_subd_edit_kind>());

auto edit_topology(ON_SubD& subd, const rasm_rhino_subd_edit& request, std::span<const rasm_rhino_subd_component> rows, ON_SimpleArray<int>& components) -> std::expected<void, Refusal> {
    return build_from(
        [&](auto edit, const std::vector<ON_SubDComponentPtr>& selected) {
            ankerl::unordered_dense::set<std::uint64_t> prior;
            prior.reserve(std::size_t{subd.VertexCount()} + subd.EdgeCount() + subd.FaceCount());
            visit_components(subd, [&](ON_COMPONENT_INDEX index) { prior.insert(component_key(index)); });
            return edit(subd, request.parameters, selected).transform([&] {
                ON_SimpleArray<int> added;
                visit_components(subd, [&](ON_COMPONENT_INDEX index) {
                    const std::array encoded{static_cast<int>(index.m_type), index.m_index};
                    added.Append(prior.contains(component_key(index)) ? 0 : static_cast<int>(encoded.size()), encoded.data());
                });
                components = std::move(added);
            });
        },
        edits.decode(request.kind),
        decode_each(rows, [&](rasm_rhino_subd_component row) { return component_of(subd, row); }));
}

// --- [PATCHES] -------------------------------------------------------------------------

auto patches_of(const ON_SubD& subd, ON_SubD::NurbsSurfaceType kind, ON_SimpleArray<int>& regions, ON_SimpleArray<ON_Geometry*>& surfaces) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_SubDFaceRegionAndNurbs> patches;
    const auto clear =
        boost::scope::scope_exit{[&] { std::ranges::for_each(patches, [](const ON_SubDFaceRegionAndNurbs& patch) { const std::unique_ptr<ON_NurbsSurface> released{patch.m_nurbs_surface}; }); }};
    const auto count = subd.GetSurfaceNurbs(kind, patches);
    constexpr auto stride = 2U + ON_SubDComponentRegionIndex::IndexCapacity;
    const auto valid_patch = [](const ON_SubDFaceRegionAndNurbs& patch) {
        return patch.m_nurbs_surface != nullptr && patch.m_face_region.m_face_region.m_region_index.m_subdivision_count <= ON_SubDComponentRegionIndex::IndexCapacity;
    };
    ON_SimpleArray<int> addresses;
    ON_SimpleArray<ON_Geometry*> geometry;
    return require(count == patches.UnsignedCount() && std::ranges::all_of(patches, valid_patch), Refusal::failed)
        .and_then([&] { return require(count <= std::numeric_limits<int>::max() / stride, Refusal::out_of_range); })
        .and_then([&] { return require(count == 0 || (addresses.Reserve(std::size_t{count} * stride) && geometry.Reserve(count)), Refusal::out_of_memory); })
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

auto show_subd(const CRhinoSubDObject& target, CRhinoDoc& doc, std::optional<std::reference_wrapper<const ON_SubD>> geometry) -> void {
    const auto dynamic_preview = [&] {
        ON_SubDRef held;
        const auto& _ = held.CopySubD(geometry->get());
        target.SetDynamicDisplayForExperts(held);
    };
    geometry ? dynamic_preview() : target.ClearDynamicDisplayForExperts();
    doc.Regen();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_subd_edit(void* staged, const rasm_rhino_subd_edit* edit, void* new_components) noexcept {
    return boundary(
        [&](const rasm_rhino_subd_edit& request, ON_SimpleArray<int>& components) {
            const auto subd = present(static_cast<ON_Geometry*>(staged), Refusal::invalid).and_then([](ON_Geometry& geometry) { return present(ON_SubD::Cast(&geometry), Refusal::mismatched); });
            return build_from(
                [&](ON_SubD& held, std::span<const rasm_rhino_subd_component> rows) { return edit_topology(held, request, rows, components); }, subd, elements_of(request.components, request.count));
        },
        borrowed(edit),
        borrowed(static_cast<ON_SimpleArray<int>*>(new_components)));
}

extern "C" rasm_rhino_status rasm_rhino_modeling_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces) noexcept {
    return boundary(
        [=](ON_SimpleArray<int>& addresses, ON_SimpleArray<ON_Geometry*>& geometry) {
            return build_from(
                [&](const ON_SubD& source, ON_SubD::NurbsSurfaceType patch_kind) {
                    return require(patch_kind != ON_SubD::NurbsSurfaceType::Unset, Refusal::invalid).and_then([&] { return patches_of(source, patch_kind, addresses, geometry); });
                },
                geometry_of<ON_SubD>(subd),
                enumerator_of(static_cast<ON_SubD::NurbsSurfaceType>(size)));
        },
        borrowed(static_cast<ON_SimpleArray<int>*>(regions)),
        borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

extern "C" rasm_rhino_status rasm_rhino_modeling_subd_shown_set(rasm_rhino_object subject, const void* _Nullable geometry) noexcept {
    return boundary([=] {
        return build_from(
            show_subd, object_of(subject).and_then(cast<CRhinoSubDObject>), document_of(subject.document), decode_optional(borrowed(static_cast<const ON_Geometry*>(geometry)), cast<ON_SubD>));
    });
}

}
