#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    for (const auto [component, value] : std::views::zip(components, marks)) {
        component.*user = ON_U{.i = value};
    }
}

auto straighten(const ON_Brep& brep, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return positive(tolerance).transform([&brep](double checked) -> std::unique_ptr<ON_Geometry> {
        std::unique_ptr<ON_Brep> straightened{ON_Brep::New(brep)};
        RhinoStraightenBrep(*straightened, checked);
        return straightened;
    });
}

auto merge_faces(const ON_Brep& brep, std::int32_t face0, std::int32_t face1, double tolerance, double angle_tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_COMPONENT_INDEX first{ON_COMPONENT_INDEX::brep_face, face0};
    const ON_COMPONENT_INDEX second{ON_COMPONENT_INDEX::brep_face, face1};
    if (brep.Face(first) == nullptr || brep.Face(second) == nullptr) {
        return std::unexpected{Refusal::Outside};
    }
    if (face0 == face1) {
        return std::unexpected{Refusal::Invalid};
    }
    return positive(tolerance).and_then([&brep, first, second, angle_tolerance](double distance) {
        return positive(angle_tolerance).and_then([&brep, first, second, distance](double angle) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
            std::unique_ptr<ON_Brep> merged{ON_Brep::New(brep)};
            if (!RhinoMergeCylindricalFaces(*merged, first, second, distance, angle)) {
                return std::unexpected{Refusal::Declined};
            }
            return merged;
        });
    });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (vertex_marks.size() != brep.m_V.UnsignedCount() || edge_marks.size() != brep.m_E.UnsignedCount()) {
        return std::unexpected{Refusal::Mismatched};
    }
    return positive(tolerance).and_then([&brep, vertex_marks, edge_marks](double checked) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
        std::unique_ptr<ON_Brep> combined{ON_Brep::New(brep)};
        mark(combined->m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
        mark(combined->m_E, &ON_BrepEdge::m_edge_user, edge_marks);
        if (!RhinoBrepCombineMarkedVerticesAndEdges(*combined, checked)) {
            return std::unexpected{Refusal::Declined};
        }
        return combined;
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_modeling_brep_straighten(const void* _Nonnull brep, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    return status_of(cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)).and_then([tolerance](const ON_Brep& source) { return straighten(source, tolerance); }), *straightened);
}

extern "C" RasmRhinoStatus
rasm_rhino_modeling_faces_merge(const void* _Nonnull brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged) noexcept {
    return status_of(cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)).and_then([face0, face1, tolerance, angle_tolerance](const ON_Brep& source) {
        return merge_faces(source, face0, face1, tolerance, angle_tolerance);
    }),
                     *merged);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_topology_combine(const void* _Nonnull brep,
                                                                const int32_t* _Nullable vertex_marks,
                                                                size_t vertex_count,
                                                                const int32_t* _Nullable edge_marks,
                                                                size_t edge_count,
                                                                double tolerance,
                                                                void* _Nullable* _Nonnull combined) noexcept {
    return status_of(elements_of(vertex_marks, vertex_count).and_then([edge_marks, edge_count, brep, tolerance](std::span<const std::int32_t> vertices) {
        return elements_of(edge_marks, edge_count).and_then([vertices, brep, tolerance](std::span<const std::int32_t> edges) {
            return cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)).and_then([vertices, edges, tolerance](const ON_Brep& source) { return combine_topology(source, vertices, edges, tolerance); });
        });
    }),
                     *combined);
}

}
