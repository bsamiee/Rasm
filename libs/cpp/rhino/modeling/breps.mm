#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    std::ranges::for_each(std::views::indices(components.Count()), [&](int index) { components[index].*user = ON_U{.i = marks[static_cast<std::size_t>(index)]}; });
}

auto merge_cylindrical_faces(std::int32_t face0, std::int32_t face1, const ON_Brep& brep, double tolerance, double angle_tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_COMPONENT_INDEX first{ON_COMPONENT_INDEX::brep_face, face0};
    const ON_COMPONENT_INDEX second{ON_COMPONENT_INDEX::brep_face, face1};
    return require(brep.Face(first) != nullptr && brep.Face(second) != nullptr, Refusal::out_of_range).and_then([&] { return require(first != second, Refusal::invalid); }).and_then([&] {
        return modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)},
            [first, second, tolerance, angle_tolerance](ON_Brep& merged) { return RhinoMergeCylindricalFaces(merged, first, second, tolerance, angle_tolerance); });
    });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance, std::optional<bool&> complete)
    -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const auto aligned = vertex_marks.size() == brep.m_V.UnsignedCount() && edge_marks.size() == brep.m_E.UnsignedCount();
    auto owned = std::unique_ptr<ON_Brep>{aligned ? ON_Brep::New(brep) : nullptr};
    return require(owned != nullptr, aligned ? Refusal::out_of_memory : Refusal::mismatched).and_then([&] {
            auto& combined = *owned;
            mark(combined.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
            mark(combined.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
            const bool all = RhinoBrepCombineMarkedVerticesAndEdges(combined, tolerance);
            const bool changed = all || combined.m_V.Count() < std::ranges::count_if(brep.m_V, [](int index) { return index >= 0; }, &ON_BrepVertex::m_vertex_index)
                || combined.m_E.Count() < std::ranges::count_if(brep.m_E, [](int index) { return index >= 0; }, &ON_BrepEdge::m_edge_index);
            auto seams = combined.m_E | std::views::filter([](const ON_BrepEdge& edge) { return edge.m_tolerance < 0 && edge.m_ti.Count() > 1; });
            const auto bound = seams.empty() ? tolerance : tolerance + std::ranges::fold_left(brep.m_E | std::views::transform(&ON_BrepEdge::m_tolerance), 0.0, std::ranges::max);
            std::ranges::for_each(seams, [bound](ON_BrepEdge& edge) { edge.m_tolerance = bound; });
            return require(changed, Refusal::declined)
                .and_then([&] { return require(combined.IsValid(), Refusal::invalid); })
                .transform([&] {
                    std::ranges::for_each(complete, [all](bool& out) { out = all; });
                    return std::move(owned);
                });
        });
}

auto topology_edit(ON_Brep& staged, const rasm_rhino_brep_topology_edit& edit) -> std::expected<void, Refusal> {
    switch (edit.kind) {
    case rasm_rhino_brep_topology_kind_collapse_edge: {
        const auto& [edge, vertex, close_gap, _] = edit.edit.collapse;
        return require(staged.Edge({ON_COMPONENT_INDEX::brep_edge, edge}) != nullptr && (vertex == -1 || staged.Vertex({ON_COMPONENT_INDEX::brep_vertex, vertex}) != nullptr), Refusal::out_of_range)
            .and_then([&] { return require(staged.CollapseEdge(edge, close_gap, vertex), Refusal::declined); })
            .transform([&] {
                staged.Compact();
                staged.SetTolerancesBoxesAndFlags(true, true);
            });
    }
    case rasm_rhino_brep_topology_kind_disconnect_edge:
        return require(staged.Edge({ON_COMPONENT_INDEX::brep_edge, edit.edit.edge}) != nullptr, Refusal::out_of_range).and_then([&] {
            return require(staged.DisconnectEdgeFaces(edit.edit.edge), Refusal::declined);
        });
    case rasm_rhino_brep_topology_kind_unnest:
        return enumerator_of(edit.edit.unnest.curves).and_then([&](rasm_rhino_unnest_curves curves) {
            return require(staged.RemoveNesting(edit.edit.unnest.extract_single_segments, curves != rasm_rhino_unnest_curves_trims, curves != rasm_rhino_unnest_curves_edges), Refusal::declined);
        });
    }
    return std::unexpected{Refusal::invalid};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_cylindrical_faces_merge(
    const void* brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged) noexcept {
    return boundary(borrowed(merged), [brep, face0, face1, tolerance, angle_tolerance] {
        return build_from(std::bind_front(merge_cylindrical_faces, face0, face1), geometry_of<ON_Brep>(brep), positive(tolerance), positive(angle_tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_topology_combine(const void* brep,
    const int32_t* _Nullable vertex_marks,
    size_t vertex_count,
    const int32_t* _Nullable edge_marks,
    size_t edge_count,
    double tolerance,
    void* _Nullable* _Nonnull combined,
    bool* _Nullable complete) noexcept {
    std::ranges::for_each(borrowed(complete), [](bool& out) { out = false; });
    return boundary(borrowed(combined), [=] {
        return build_from(
            std::bind_back(combine_topology, borrowed(complete)),
            geometry_of<ON_Brep>(brep),
            elements_of(vertex_marks, vertex_count),
            elements_of(edge_marks, edge_count),
            positive(tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_brep_edit(const void* brep, rasm_rhino_brep_topology_edit edit, void* _Nullable* _Nonnull result) noexcept {
    return boundary(borrowed(result), [=] {
        return geometry_of<ON_Brep>(brep).and_then([&](const ON_Brep& source) {
            auto staged = std::unique_ptr<ON_Brep>{ON_Brep::New(source)};
            return require(staged != nullptr, Refusal::out_of_memory)
                .and_then([&] { return topology_edit(*staged, edit); })
                .and_then([&] { return require(staged->IsValid(), Refusal::invalid); })
                .transform([&] { return std::move(staged); });
        });
    });
}

}
