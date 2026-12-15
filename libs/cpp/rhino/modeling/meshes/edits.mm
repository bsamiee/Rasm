#include "rhino/modeling/meshes/edits.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <expected>
#include <memory>
#include <span>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/pixels.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto perform_edit(const ON_Mesh& mesh, const rasm_rhino_mesh_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto& data = edit.data;
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_collapse_vertex>) {
                const auto [vertex, into] = data.vertex;
                const auto count = mesh.Topology().TopVertexCount();
                return values::require(vertex >= 0 && vertex < count && into >= -1 && into < count && vertex != into, values::Rhino_error::out_of_range).and_then([&] {
                    return values::modify(std::make_unique<ON_Mesh>(mesh), [&](ON_Mesh& staged) { return RhinoCollapseMeshVertex(staged, vertex, into) && staged.IsValid(); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_collapse_face>) {
                return values::require(data.face >= 0 && data.face < mesh.FaceCount(), values::Rhino_error::out_of_range).and_then([&] {
                    return values::modify(std::make_unique<ON_Mesh>(mesh), [&](ON_Mesh& staged) { return RhinoCollapseMeshFace(staged, data.face) && staged.IsValid(); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_split_edge>) {
                const auto& split = data.split;
                return values::elements_of(split.parameters, split.count)
                    .and_then([&](std::span<const double> parameters) {
                        return values::require(split.edge >= 0 && split.edge < mesh.Topology().m_tope.Count() && !parameters.empty()
                                                   && std::ranges::all_of(
                                                       parameters, [](double parameter) static { return parameter >= 0.0 && parameter <= 1.0; }),
                            values::Rhino_error::out_of_range)
                            .and_then([&] { return values::simple_array_of(parameters); });
                    })
                    .and_then([&](const ON_SimpleArray<double>& parameters) {
                        return values::modify(std::make_unique<ON_Mesh>(mesh), [&](ON_Mesh& staged) { return RhinoSplitMeshEdge(&staged, split.edge, parameters) && staged.IsValid(); });
                    });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_weld_edges>) {
                return values::elements_of(data.weld.edges, data.weld.count).and_then([&](std::span<const int32_t> indices) {
                    const auto edge_count = mesh.Topology().m_tope.Count();
                    return values::require(!indices.empty() && std::ranges::all_of(indices, [&](int index) { return index >= 0 && index < edge_count; }), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::simple_array_of(indices); })
                        .and_then([&](const ON_SimpleArray<int>& input) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoWeldMeshEdges(mesh, input)}); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_fill_attributes>) {
                const auto& fill = data.fill;
                return values::all(values::flag_set_of(fill.attributes), values::require(fill.cached_texture_coordinates >= 0, values::Rhino_error::out_of_range)).and_then([&] {
                    return values::modify(std::make_unique<ON_Mesh>(mesh), [&](ON_Mesh& staged) {
                        const auto fills = [&fill](rasm_rhino_mesh_attribute_flags attribute) { return magic_enum::enum_flags_test(fill.attributes, attribute); };
                        RhinoMeshAddMissingVertexAttributes(staged,
                            fills(rasm_rhino_mesh_attribute_flags_normals),
                            fills(rasm_rhino_mesh_attribute_flags_texture_coordinates),
                            fills(rasm_rhino_mesh_attribute_flags_colors),
                            fills(rasm_rhino_mesh_attribute_flags_curvatures),
                            fill.cached_texture_coordinates,
                            values::color_of(fill.color));
                        return true;
                    });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_compute_curvature>) {
                return values::modify(std::make_unique<ON_Mesh>(mesh), [&](ON_Mesh& staged) { return RhinoComputePrincipalMeshCurvatures(staged, data.uses_laplacian); });
            }
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_mesh_edit_apply(const void* mesh, const rasm_rhino_mesh_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [=](const rasm_rhino_mesh_edit& request) { return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return perform_edit(source, request); }); },
        values::borrowed(edit));
}

}
