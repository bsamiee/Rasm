#include "rhino/modeling/meshes/edits.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto perform_edit(const ON_Mesh& mesh, const rasm_rhino_mesh_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto& data = edit.data;
    const auto inside = [](int index, int count) static { return index >= 0 && index < count; };
    const auto edited = [&mesh](std::predicate<ON_Mesh&> auto change) { return values::modify(std::make_unique<ON_Mesh>(mesh), change); };
    const auto reshaped = [&edited](std::predicate<ON_Mesh&> auto change) { return edited([&change](ON_Mesh& staged) { return std::invoke(change, staged) && staged.IsValid(); }); };
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_collapse_vertex>) {
                const auto [vertex, into] = data.vertex;
                const auto count = mesh.Topology().TopVertexCount();
                return values::require(inside(vertex, count) && (into == -1 || inside(into, count)) && vertex != into, values::Rhino_error::out_of_range).and_then([&] {
                    return reshaped([&](ON_Mesh& staged) { return RhinoCollapseMeshVertex(staged, vertex, into); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_collapse_face>) {
                return values::require(inside(data.face, mesh.FaceCount()), values::Rhino_error::out_of_range).and_then([&] {
                    return reshaped([&data](ON_Mesh& staged) { return RhinoCollapseMeshFace(staged, data.face); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_split_edge>) {
                const auto& split = data.split;
                return values::elements_of(split.parameters, split.count)
                    .and_then([&](std::span<const double> parameters) {
                        return values::require(inside(split.edge, mesh.Topology().m_tope.Count()) && !parameters.empty()
                                                   && std::ranges::all_of(parameters, [](double parameter) static { return ON_Interval::ZeroToOne.Includes(parameter); }),
                            values::Rhino_error::out_of_range)
                            .and_then([&] { return values::simple_array_of(parameters); });
                    })
                    .and_then([&](const ON_SimpleArray<double>& parameters) { return reshaped([&](ON_Mesh& staged) { return RhinoSplitMeshEdge(&staged, split.edge, parameters); }); });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_weld_edges>) {
                return values::elements_of(data.weld.edges, data.weld.count).and_then([&](std::span<const std::int32_t> edges) {
                    return values::require(!edges.empty() && std::ranges::all_of(edges, std::bind_back(inside, mesh.Topology().m_tope.Count())), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::simple_array_of(edges); })
                        .and_then([&](const ON_SimpleArray<int>& welded) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoWeldMeshEdges(mesh, welded)}); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_edit_kind_fill_attributes>) {
                const auto& fill = data.fill;
                const auto fills = [&fill](rasm_rhino_mesh_attribute_flags attribute) { return magic_enum::enum_flags_test(fill.attributes, attribute); };
                return values::all(values::flag_set_of(fill.attributes), values::require(fill.cached_texture_coordinates >= 0, values::Rhino_error::out_of_range)).and_then([&] {
                    return edited([&](ON_Mesh& staged) {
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
                return edited([&data](ON_Mesh& staged) { return RhinoComputePrincipalMeshCurvatures(staged, data.uses_laplacian); });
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
