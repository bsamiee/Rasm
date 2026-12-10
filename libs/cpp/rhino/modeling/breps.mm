#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/boundary.hpp"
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
    return modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)}, [tolerance](ON_Brep& straightened) { return RhinoStraightenBrep(straightened, tolerance) > 0; });
}

auto merge_cylindrical_faces(std::int32_t face0, std::int32_t face1, const ON_Brep& brep, double tolerance, double angle_tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_COMPONENT_INDEX first{ON_COMPONENT_INDEX::brep_face, face0};
    const ON_COMPONENT_INDEX second{ON_COMPONENT_INDEX::brep_face, face1};
    return brep.Face(first) == nullptr || brep.Face(second) == nullptr ? std::unexpected{Refusal::out_of_range}
           : face0 == face1 ? std::unexpected{Refusal::invalid}
                            : modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)},
                                     [first, second, tolerance, angle_tolerance](ON_Brep& merged) { return RhinoMergeCylindricalFaces(merged, first, second, tolerance, angle_tolerance); });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return vertex_marks.size() != brep.m_V.UnsignedCount() || edge_marks.size() != brep.m_E.UnsignedCount()
               ? std::unexpected{Refusal::mismatched}
               : modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)}, [vertex_marks, edge_marks, tolerance](ON_Brep& combined) {
                     mark(combined.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
                     mark(combined.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
                     return RhinoBrepCombineMarkedVerticesAndEdges(combined, tolerance);
                 });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_brep_straighten(const void* brep, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    return boundary(borrowed(straightened), [brep, tolerance] { return build_from(straighten, geometry_of<ON_Brep>(brep), positive(tolerance)); });
}

extern "C" rasm_rhino_status
rasm_rhino_modeling_cylindrical_faces_merge(const void* brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged) noexcept {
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
                                                                  void* _Nullable* _Nonnull combined) noexcept {
    return boundary(borrowed(combined), [brep, vertex_marks, vertex_count, edge_marks, edge_count, tolerance] {
        return build_from(combine_topology, geometry_of<ON_Brep>(brep), elements_of(vertex_marks, vertex_count), elements_of(edge_marks, edge_count), positive(tolerance));
    });
}

}
