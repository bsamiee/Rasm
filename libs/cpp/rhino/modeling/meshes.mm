#include "rhino/modeling/meshes.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <opennurbs_plus_meshbooleans_impl.h>
#include <rhinoSdkMeshUtilities.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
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
#include "rhino/values/pixels.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

auto perform_edit(const ON_Mesh& mesh, const rhino_mesh_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto& data = edit.data;
    const auto inside = [](int index, int count) static { return index >= 0 && index < count; };
    const auto edited = [&mesh](std::predicate<ON_Mesh&> auto change) { return values::modify(std::make_unique<ON_Mesh>(mesh), change); };
    const auto reshaped = [&edited](std::predicate<ON_Mesh&> auto change) { return edited([&change](ON_Mesh& staged) { return std::invoke(change, staged) && staged.IsValid(); }); };
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_collapse_vertex>) {
                const auto [vertex, into] = data.vertex;
                const auto count = mesh.Topology().TopVertexCount();
                return values::require(inside(vertex, count) && (into == -1 || inside(into, count)) && vertex != into, values::Rhino_error::out_of_range).and_then([&] {
                    return reshaped([&](ON_Mesh& staged) { return RhinoCollapseMeshVertex(staged, vertex, into); });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_collapse_face>) {
                return values::require(inside(data.face, mesh.FaceCount()), values::Rhino_error::out_of_range).and_then([&] {
                    return reshaped([&data](ON_Mesh& staged) {
                        const bool collapsed = RhinoCollapseMeshFace(staged, data.face);
                        staged.CullDegenerateFaces();
                        return collapsed && staged.Compact();
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_split_edge>) {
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
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_weld_edges>) {
                return values::elements_of(data.weld.edges, data.weld.count).and_then([&](std::span<const std::int32_t> edges) {
                    return values::require(!edges.empty() && std::ranges::all_of(edges, std::bind_back(inside, mesh.Topology().m_tope.Count())), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::simple_array_of(edges); })
                        .and_then([&](const ON_SimpleArray<int>& welded) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoWeldMeshEdges(mesh, welded)}); });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_unweld_vertices>) {
                const auto& unweld = data.unweld;
                return values::elements_of(unweld.vertices, unweld.count)
                    .and_then([&](std::span<const std::int32_t> vertices) {
                        return values::require(!vertices.empty(), values::Rhino_error::declined)
                            .and_then([&] { return values::require(std::ranges::all_of(vertices, std::bind_back(inside, mesh.Topology().TopVertexCount())), values::Rhino_error::out_of_range); })
                            .and_then([&] { return values::simple_array_of(vertices); });
                    })
                    .and_then([&](ON_SimpleArray<int> vertices) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoUnWeldMeshVertexes(mesh, std::move(vertices), unweld.modifies_normals)}); });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_fill_attributes>) {
                const auto& fill = data.fill;
                const auto fills = [&fill](rhino_mesh_attribute_flags attribute) { return magic_enum::enum_flags_test(fill.attributes, attribute); };
                return values::all(values::flag_set_of(fill.attributes), values::require(fill.cached_texture_coordinates >= 0, values::Rhino_error::out_of_range)).and_then([&] {
                    return edited([&](ON_Mesh& staged) {
                        RhinoMeshAddMissingVertexAttributes(staged,
                            fills(rhino_mesh_attribute_flags_normals),
                            fills(rhino_mesh_attribute_flags_texture_coordinates),
                            fills(rhino_mesh_attribute_flags_colors),
                            fills(rhino_mesh_attribute_flags_curvatures),
                            fill.cached_texture_coordinates,
                            values::color_of(fill.color));
                        return true;
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_compute_curvature>) {
                return edited([&data](ON_Mesh& staged) { return RhinoComputePrincipalMeshCurvatures(staged, data.uses_laplacian); });
            }
        });
}

// --- [JOINS]

constexpr values::Overloaded fact_of{
    [](rhino_mesh_boolean_fact_kind kind, const ON_3dPoint& end) static {
        return rhino_mesh_boolean_fact{.point = std::bit_cast<rhino_point>(end), .first = 0, .second = 0, .kind = kind, .reserved = 0U};
    },
    [](rhino_mesh_boolean_fact_kind kind, ON_2dex pair) static { return rhino_mesh_boolean_fact{.point = {}, .first = pair.i, .second = pair.j, .kind = kind, .reserved = 0U}; },
    [](rhino_mesh_boolean_fact_kind kind, int output) static { return rhino_mesh_boolean_fact{.point = {}, .first = output, .second = 0, .kind = kind, .reserved = 0U}; }
};

auto combine(const ON_SimpleArray<const ON_Mesh*>& first,
    std::optional<const ON_SimpleArray<const ON_Mesh*>&> second,
    const rhino_mesh_boolean& request,
    ON_SimpleArray<ON_Mesh*>& meshes,
    const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    ON_3dPointArray open_cut_ends;
    ON_SimpleArray<ON_2dex> unmerged_pairs;
    ON_SimpleArray<int> open_outputs;
    ON_SimpleArray<ON_2dex> failed_pairs;
    ON_ClassArray<ON_SimpleArray<int>> sources;
    ON_SimpleArray<ON_Mesh*> made;
    bool changed{};
    values::Cancellation asked{request.cancellation};
    const auto stop = asked.terminator();
    auto* const cancel = stop ? &*stop : nullptr;
    const MxBooleanOptions options{
        .m_open_cut_ends = &open_cut_ends,
        .m_unmerged_output_pairs = &unmerged_pairs,
        .m_open_outputs_of_closed_inputs = &open_outputs,
        .m_failed_input_pairs = &failed_pairs,
        .m_complete_open_cuts = request.completes_open_cuts,
        .m_resolve_self_intersections = request.resolves_self_intersections
    };
    const auto discard = boost::scope::scope_exit{[&made] { std::ranges::for_each(made, std::default_delete<ON_Mesh>{}); }};
    const auto input_count = first.UnsignedCount() + (second ? second->UnsignedCount() : 0U);
    return values::build_from(
        [&](double tolerance, double overlap) {
            const auto ran = [&](auto run, const auto&... sets) -> std::expected<bool, values::Rhino_error> {
                return run(sets..., tolerance, overlap, &changed, made, nullptr, nullptr, nullptr, cancel, nullptr, &sources, &options);
            };
            const auto paired = [&](auto run) -> std::expected<bool, values::Rhino_error> {
                return second.transform([&](const ON_SimpleArray<const ON_Mesh*>& other) { return ran(run, first, other); }).value_or(std::unexpected{values::Rhino_error::invalid});
            };
            return values::require(!asked.requested(), values::Rhino_error::declined)
                .and_then([&] {
                    return values::visit_enumerator(request.kind,
                        values::Overloaded{
                            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_union>) {
                                const auto unite = [&](const ON_SimpleArray<const ON_Mesh*>& inputs) {
                                    return ran([](auto&&... arguments) static { return MX_MeshMeshBooleanUnion(std::forward<decltype(arguments)>(arguments)...); }, inputs);
                                };
                                return second ? values::simple_array_of(std::views::concat(first, *second)).and_then(unite) : unite(first);
                            },
                            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_intersection>) {
                                return paired([](auto&&... arguments) static { return MX_MeshMeshBooleanIntersection(std::forward<decltype(arguments)>(arguments)...); });
                            },
                            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_difference>) {
                                return paired([](auto&&... arguments) static { return MX_MeshMeshBooleanDifference(std::forward<decltype(arguments)>(arguments)...); });
                            },
                            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_split>) {
                                return paired([](auto&&... arguments) static { return MX_MeshMeshBooleanSplit(std::forward<decltype(arguments)>(arguments)...); });
                            }
                        });
                })
                .and_then([&](bool accepted) {
                    return values::require(!asked.requested(), values::Rhino_error::declined)
                        .and_then([&, accepted] {
                            return values::require(!accepted
                                                       || ((!changed || sources.Count() == made.Count())
                                                           && std::ranges::all_of(sources | std::views::join, [input_count](int index) { return index >= 0 && std::cmp_less(index, input_count); })),
                                values::Rhino_error::failed);
                        })
                        .transform([&, accepted] {
                            const auto facts_of = [](rhino_mesh_boolean_fact_kind kind, const auto& found) { return found | std::views::transform(std::bind_front(fact_of, kind)); };
                            const auto contributors = std::views::enumerate(sources) | std::views::transform([](const auto& entry) {
                                const auto& [output, input] = entry;
                                return input | std::views::transform([output](int index) { return fact_of(rhino_mesh_boolean_fact_kind_contributor, ON_2dex{static_cast<int>(output), index}); });
                            }) | std::views::join;
                            const auto unchanged = accepted && !changed ? std::optional{fact_of(rhino_mesh_boolean_fact_kind_unchanged, 0)} : std::nullopt;
                            const auto declined = accepted ? std::nullopt : std::optional{fact_of(rhino_mesh_boolean_fact_kind_declined, 0)};
                            const auto facts = std::views::concat(facts_of(rhino_mesh_boolean_fact_kind_open_cut_end, open_cut_ends),
                                                   facts_of(rhino_mesh_boolean_fact_kind_unmerged_pair, unmerged_pairs),
                                                   facts_of(rhino_mesh_boolean_fact_kind_open_result, open_outputs),
                                                   facts_of(rhino_mesh_boolean_fact_kind_failed_pair, failed_pairs),
                                                   unchanged,
                                                   declined,
                                                   contributors)
                                               | std::ranges::to<std::vector>();
                            values::deliver(receiver, facts);
                            if (accepted) {
                                meshes = std::move(made);
                            }
                        });
                });
        },
        values::positive(request.tolerance),
        values::valid(request.overlap_tolerance).and_then([](double overlap) static {
            return values::require(overlap >= 0.0, values::Rhino_error::out_of_range).transform([overlap] { return overlap; });
        }));
}

// --- [FIELDS]

auto laplacian(const ON_Mesh& mesh, std::span<const double> field) -> std::expected<ON_SimpleArray<double>, values::Rhino_error> {
    return values::require(
        std::ranges::all_of(field, [](double value) static { return ON_IsValid(value); }) && std::cmp_equal(field.size(), mesh.Topology().TopVertexCount()), values::Rhino_error::mismatched)
        .and_then([&] { return values::simple_array_of(field); })
        .and_then([&](ON_SimpleArray<double> computed) {
            return values::require(RhinoApplyTopologyLaplacianToScalar(mesh, computed), values::Rhino_error::declined).transform([&] { return std::move(computed); });
        });
}

auto analyze_topology(const ON_Mesh& mesh) -> rhino_mesh_topology {
    const auto& topology = mesh.Topology();
    const int vertex_count = topology.TopVertexCount();
    const int edge_count = topology.TopEdgeCount();
    const int face_count = topology.TopFaceCount();

    std::vector<int> parents(static_cast<std::size_t>(std::max(face_count, 0)));
    std::iota(parents.begin(), parents.end(), 0);
    const auto find_root = [&parents](int index) {
        int root = index;
        while (parents[static_cast<std::size_t>(root)] != root) {
            root = parents[static_cast<std::size_t>(root)];
        }
        for (int cursor = index; parents[static_cast<std::size_t>(cursor)] != root;) {
            const int next = parents[static_cast<std::size_t>(cursor)];
            parents[static_cast<std::size_t>(cursor)] = root;
            cursor = next;
        }
        return root;
    };

    int naked_edges{};
    int non_manifold_edges{};
    int active_edges{};
    std::ranges::for_each(std::views::indices(edge_count), [&](int index) {
        const auto& edge = topology.m_tope[index];
        if (edge.m_topf_count <= 0) {
            return;
        }
        ++active_edges;
        if (edge.m_topf_count == 1) {
            ++naked_edges;
        } else if (edge.m_topf_count > 2) {
            ++non_manifold_edges;
        }
        const int first_root = find_root(edge.m_topfi[0]);
        std::ranges::for_each(std::views::iota(1, edge.m_topf_count), [&](int side) {
            const int other_root = find_root(edge.m_topfi[side]);
            if (other_root != first_root) {
                parents[static_cast<std::size_t>(other_root)] = first_root;
            }
        });
    });

    int active_vertices{};
    int isolated_vertices{};
    int non_manifold_vertices{};
    std::vector<int> incident_faces;
    std::vector<int> queue;
    std::vector<std::uint8_t> visited;
    std::ranges::for_each(std::views::indices(vertex_count), [&](int index) {
        const auto& vertex = topology.m_topv[index];
        incident_faces.clear();
        std::ranges::for_each(std::views::indices(vertex.m_tope_count), [&](int slot) {
            const auto& edge = topology.m_tope[vertex.m_topei[slot]];
            std::ranges::for_each(std::views::indices(edge.m_topf_count), [&](int side) {
                const int face_index = edge.m_topfi[side];
                if (!std::ranges::contains(incident_faces, face_index)) {
                    incident_faces.push_back(face_index);
                }
            });
        });
        if (incident_faces.empty()) {
            ++isolated_vertices;
            return;
        }
        ++active_vertices;
        visited.assign(incident_faces.size(), 0U);
        queue.clear();
        visited[0] = 1U;
        queue.push_back(incident_faces[0]);
        for (std::size_t cursor{}; cursor < queue.size(); ++cursor) {
            const int current = queue[cursor];
            std::ranges::for_each(std::views::indices(vertex.m_tope_count), [&](int slot) {
                const auto& edge = topology.m_tope[vertex.m_topei[slot]];
                const auto attached = std::views::counted(edge.m_topfi, edge.m_topf_count);
                if (!std::ranges::contains(attached, current)) {
                    return;
                }
                std::ranges::for_each(attached, [&](int neighbor) {
                    const auto found = std::ranges::find(incident_faces, neighbor);
                    if (found != incident_faces.end()) {
                        const auto position = static_cast<std::size_t>(found - incident_faces.begin());
                        if (visited[position] == 0U) {
                            visited[position] = 1U;
                            queue.push_back(neighbor);
                        }
                    }
                });
            });
        }
        if (queue.size() < incident_faces.size()) {
            ++non_manifold_vertices;
        }
    });

    int components{};
    std::ranges::for_each(std::views::indices(face_count), [&](int index) {
        if (find_root(index) == index) {
            ++components;
        }
    });

    return rhino_mesh_topology{
        .topology_vertices = vertex_count,
        .topology_edges = edge_count,
        .faces = face_count,
        .naked_edges = naked_edges,
        .non_manifold_edges = non_manifold_edges,
        .non_manifold_vertices = non_manifold_vertices,
        .isolated_vertices = isolated_vertices,
        .components = components,
        .euler_characteristic = active_vertices - active_edges + face_count,
        .invalid_samples = 0,
        .total_angle_defect = std::numeric_limits<double>::quiet_NaN(),
        .has_total_angle_defect = false,
        .reserved = {}
    };
}

auto field_of(const ON_Mesh& mesh, rhino_mesh_field field, ON_SimpleArray<double>& result) -> std::expected<rhino_mesh_topology, values::Rhino_error> {
    ON_SimpleArray<double> samples;
    double global_defect = ON_UNSET_VALUE;
    const auto accepted = [](bool answered) static { return values::require(answered, values::Rhino_error::declined); };
    const auto voronoi = [&](bool by_topology) {
        return values::require(mesh.QuadCount() == 0, values::Rhino_error::mismatched).and_then([&] { return accepted(MeshVoronoiAreas(mesh, samples, by_topology)); });
    };
    return values::visit_enumerator(field,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_mesh_field_voronoi>) { return voronoi(false); },
            [&](magic_enum::enum_constant<rhino_mesh_field_topology_voronoi>) { return voronoi(true); },
            [&](magic_enum::enum_constant<rhino_mesh_field_gaussian>) { return accepted(RhinoDiscreteGaussianMeshCurvature(mesh, samples, &global_defect)); },
            [&](magic_enum::enum_constant<rhino_mesh_field_gaussian_boundary>) { return accepted(RhinoDiscreteGaussianMeshCurvatureIncludingNaked(mesh, samples)); },
            [&](magic_enum::enum_constant<rhino_mesh_field_dihedral_mean>) { return accepted(RhinoDihedralMeanMeshCurvature(mesh, samples)); },
            [&](magic_enum::enum_constant<rhino_mesh_field_dihedral_mean_boundary>) { return accepted(RhinoDihedralMeanMeshCurvatureIncludingNaked(mesh, samples)); },
            [&](magic_enum::enum_constant<rhino_mesh_field_laplacian_mean>) { return accepted(RhinoLaplacianMeanMeshCurvature(mesh, samples)); }
        })
        .and_then([&] {
            const auto count = field == rhino_mesh_field_topology_voronoi ? mesh.Topology().TopVertexCount() : mesh.VertexCount();
            return values::require(samples.Count() == count, values::Rhino_error::mismatched);
        })
        .transform([&] {
            int invalid_samples{};
            std::ranges::for_each(samples, [&invalid_samples](double& value) {
                if (!ON_IsValid(value)) {
                    value = std::numeric_limits<double>::quiet_NaN();
                    ++invalid_samples;
                }
            });
            auto topology = analyze_topology(mesh);
            topology.invalid_samples = invalid_samples;
            const bool closed_manifold = topology.faces > 0 && topology.naked_edges == 0 && topology.non_manifold_edges == 0 && topology.non_manifold_vertices == 0;
            if (field == rhino_mesh_field_gaussian && closed_manifold) {
                topology.total_angle_defect = ON_IsValid(global_defect) ? global_defect : ON_2PI * static_cast<double>(topology.euler_characteristic);
                topology.has_total_angle_defect = ON_IsValid(topology.total_angle_defect);
            }
            result = std::move(samples);
            return topology;
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDITS]

extern "C" rhino_status rhino_mesh_edit_apply(const void* mesh, const rhino_mesh_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [=](const rhino_mesh_edit& request) { return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return perform_edit(source, request); }); },
        values::borrowed(edit));
}

// --- [JOINS]

extern "C" rhino_status rhino_mesh_join_create(const void* meshes, const rhino_color* _Nullable missing_colors, size_t count, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [=](const ON_SimpleArray<const ON_Mesh*>& sources) {
            return values::elements_of(missing_colors, count)
                .and_then([&](std::span<const rhino_color> colors) {
                    return values::require(colors.size() <= sources.UnsignedCount(), values::Rhino_error::mismatched).and_then([&] { return values::simple_array_of(colors, values::color_of); });
                })
                .and_then([&](const ON_SimpleArray<ON_Color>& defaults) {
                    return values::modify(std::make_unique<ON_Mesh>(),
                        [&](ON_Mesh& joined) { return RhinoJoinMeshesPreservingVertexAttributes(sources, joined, defaults.Count() == 0 ? nullptr : &defaults) && joined.IsValid(); });
                });
        },
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(meshes)));
}

extern "C" rhino_status rhino_mesh_boolean_create(const void* first, const void* _Nullable second, const rhino_mesh_boolean* boolean, void* meshes, rhino_rows facts) noexcept {
    return values::boundary(
        [second](const ON_SimpleArray<const ON_Mesh*>& inputs, const rhino_mesh_boolean& request, ON_SimpleArray<ON_Mesh*>& results, const rhino_rows& receiver) {
            return combine(inputs, values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(second)), request, results, receiver);
        },
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(first)),
        values::borrowed(boolean),
        values::borrowed(static_cast<ON_SimpleArray<ON_Mesh*>*>(meshes)),
        values::receiver_of(facts));
}

// --- [FIELDS]

extern "C" rhino_status rhino_mesh_field_read(const void* mesh, rhino_mesh_field field, void* vertex_values, double* total_angle_defect) noexcept {
    return values::boundary(
        values::borrowed(total_angle_defect),
        [=](ON_SimpleArray<double>& out) {
            return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return field_of(source, field, out); }).transform([](const rhino_mesh_topology& topology) static noexcept {
                return topology.has_total_angle_defect ? topology.total_angle_defect : std::numeric_limits<double>::quiet_NaN();
            });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(vertex_values)));
}

extern "C" rhino_status rhino_mesh_field_read_diagnosed(const void* mesh, rhino_mesh_field field, void* vertex_values, rhino_mesh_topology* topology) noexcept {
    return values::boundary(
        values::borrowed(topology),
        [=](ON_SimpleArray<double>& out) { return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return field_of(source, field, out); }); },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(vertex_values)));
}

extern "C" rhino_status rhino_mesh_laplacian_read(const void* mesh, const double* input, size_t count, void* vertex_values) noexcept {
    return values::boundary(
        [=](ON_SimpleArray<double>& out) {
            return values::build_from(laplacian, values::as<ON_Mesh>(mesh), values::elements_of(input, count)).transform([&out](ON_SimpleArray<double> computed) { out = std::move(computed); });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(vertex_values)));
}

}
