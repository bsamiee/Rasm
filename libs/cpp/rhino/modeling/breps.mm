#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>

#include "rhino/modeling/geometry.hpp"
#include "rhino/modeling/modeling.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    for (const auto [component, value] : std::views::zip(components, marks)) {
        component.*user = ON_U{.i = value};
    }
}

auto straighten(const ON_Brep& brep, double tolerance) {
    return modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)}, [tolerance](ON_Brep& straightened) {
        RhinoStraightenBrep(straightened, tolerance);
        return true;
    });
}

auto merge_cylindrical_faces(const ON_Brep& brep, std::int32_t face0, std::int32_t face1, double tolerance, double angle_tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_COMPONENT_INDEX first{ON_COMPONENT_INDEX::brep_face, face0};
    const ON_COMPONENT_INDEX second{ON_COMPONENT_INDEX::brep_face, face1};
    return brep.Face(first) == nullptr || brep.Face(second) == nullptr ? std::unexpected{Refusal::Outside}
           : face0 == face1 ? std::unexpected{Refusal::Invalid}
                            : modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)},
                                     [first, second, tolerance, angle_tolerance](ON_Brep& merged) { return RhinoMergeCylindricalFaces(merged, first, second, tolerance, angle_tolerance); });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return vertex_marks.size() != brep.m_V.UnsignedCount() || edge_marks.size() != brep.m_E.UnsignedCount()
               ? std::unexpected{Refusal::Mismatched}
               : modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)}, [vertex_marks, edge_marks, tolerance](ON_Brep& combined) {
                     mark(combined.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
                     mark(combined.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
                     return RhinoBrepCombineMarkedVerticesAndEdges(combined, tolerance);
                 });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_modeling_brep_straighten(const void* _Nonnull brep, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    return status_of(build_from(straighten, cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)), positive(tolerance)).and_then(std::identity{}), *straightened);
}

extern "C" RasmRhinoStatus
rasm_rhino_modeling_cylindrical_faces_merge(const void* _Nonnull brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged) noexcept {
    return status_of(build_from([face0, face1](const ON_Brep& source, double distance, double angle) { return merge_cylindrical_faces(source, face0, face1, distance, angle); },
                                cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)),
                                positive(tolerance),
                                positive(angle_tolerance))
                         .and_then(std::identity{}),
                     *merged);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_topology_combine(const void* _Nonnull brep,
                                                                const int32_t* _Nullable vertex_marks,
                                                                size_t vertex_count,
                                                                const int32_t* _Nullable edge_marks,
                                                                size_t edge_count,
                                                                double tolerance,
                                                                void* _Nullable* _Nonnull combined) noexcept {
    return status_of(
        build_from(combine_topology, cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)), elements_of(vertex_marks, vertex_count), elements_of(edge_marks, edge_count), positive(tolerance))
            .and_then(std::identity{}),
        *combined);
}

}
