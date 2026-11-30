#include <rasm/rhino/modeling.h>

#include <cmath>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

auto positive(double tolerance) noexcept -> bool { return std::isfinite(tolerance) && tolerance > 0.0; }

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    for (const auto [index, value] : std::views::zip(std::views::iota(0), marks)) {
        components[index].*user = ON_U{.i = value};
    }
}

auto straighten(const ON_Brep& brep, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (!positive(tolerance)) {
        return std::unexpected{Refusal::Outside};
    }
    std::unique_ptr<ON_Brep> straightened{ON_Brep::New(brep)};
    return RhinoStraightenBrep(*straightened, tolerance) > 0 ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(straightened)} : std::unexpected{Refusal::Declined};
}

auto straighten(const ON_Surface& surface, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (!positive(tolerance)) {
        return std::unexpected{Refusal::Outside};
    }
    std::unique_ptr<ON_Surface> straightened{surface.DuplicateSurface()};
    return straightened != nullptr && RhinoMakeG1Surface(*straightened, tolerance) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(straightened)} : std::unexpected{Refusal::Declined};
}

auto merge_faces(const ON_Brep& brep, std::int32_t face0, std::int32_t face1, double tolerance, double angle_tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const int faces = brep.m_F.Count();
    const auto within = [faces](std::int32_t face) noexcept { return face >= 0 && face < faces; };
    if (!positive(tolerance) || !positive(angle_tolerance) || !within(face0) || !within(face1)) {
        return std::unexpected{Refusal::Outside};
    }
    if (face0 == face1) {
        return std::unexpected{Refusal::Invalid};
    }
    std::unique_ptr<ON_Brep> merged{ON_Brep::New(brep)};
    return RhinoMergeCylindricalFaces(*merged, ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::brep_face, face0}, ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::brep_face, face1}, tolerance, angle_tolerance)
               ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(merged)}
               : std::unexpected{Refusal::Declined};
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (vertex_marks.size() != brep.m_V.UnsignedCount() || edge_marks.size() != brep.m_E.UnsignedCount()) {
        return std::unexpected{Refusal::Mismatched};
    }
    if (!positive(tolerance)) {
        return std::unexpected{Refusal::Outside};
    }
    std::unique_ptr<ON_Brep> combined{ON_Brep::New(brep)};
    mark(combined->m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
    mark(combined->m_E, &ON_BrepEdge::m_edge_user, edge_marks);
    return RhinoBrepCombineMarkedVerticesAndEdges(*combined, tolerance) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(combined)} : std::unexpected{Refusal::Declined};
}

auto linearize(const ON_NurbsSurface& surface, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (!positive(tolerance)) {
        return std::unexpected{Refusal::Outside};
    }
    std::unique_ptr<ON_NurbsSurface> linear{ON_NurbsSurface::New()};
    return RhinoMakePiecewiseLinearSurface(surface, tolerance, *linear) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(linear)} : std::unexpected{Refusal::Declined};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_modeling_straighten(const void* _Nonnull geometry, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    const ON_Geometry& source = *static_cast<const ON_Geometry*>(geometry);
    const ON_Brep* const brep = ON_Brep::Cast(&source);
    return rasm::rhino::status_of(brep != nullptr ? rasm::rhino::straighten(*brep, tolerance)
                                                  : rasm::rhino::cast<ON_Surface>(source).and_then([tolerance](const ON_Surface& surface) { return rasm::rhino::straighten(surface, tolerance); }),
                                  *straightened);
}

RasmRhinoStatus rasm_rhino_modeling_merge_faces(const void* _Nonnull brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged) noexcept {
    return rasm::rhino::status_of(rasm::rhino::cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)).and_then([face0, face1, tolerance, angle_tolerance](const ON_Brep& source) {
        return rasm::rhino::merge_faces(source, face0, face1, tolerance, angle_tolerance);
    }),
                                  *merged);
}

RasmRhinoStatus rasm_rhino_modeling_combine_topology(const void* _Nonnull brep,
                                                     const int32_t* _Nullable vertex_marks,
                                                     size_t vertex_count,
                                                     const int32_t* _Nullable edge_marks,
                                                     size_t edge_count,
                                                     double tolerance,
                                                     void* _Nullable* _Nonnull combined) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span<const std::int32_t> vertices{vertex_marks, vertex_count};
    const std::span<const std::int32_t> edges{edge_marks, edge_count};
#pragma clang unsafe_buffer_usage end
    return rasm::rhino::status_of(rasm::rhino::cast<ON_Brep>(*static_cast<const ON_Geometry*>(brep)).and_then([vertices, edges, tolerance](const ON_Brep& source) {
        return rasm::rhino::combine_topology(source, vertices, edges, tolerance);
    }),
                                  *combined);
}

RasmRhinoStatus rasm_rhino_modeling_linearize(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull linear) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::cast<ON_NurbsSurface>(*static_cast<const ON_Geometry*>(surface)).and_then([tolerance](const ON_NurbsSurface& source) { return rasm::rhino::linearize(source, tolerance); }),
        *linear);
}
