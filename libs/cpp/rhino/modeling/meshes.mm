#include "rhino/modeling/meshes.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <opennurbs_plus_meshbooleans_impl.h>
#include <rhinoSdkMeshUtilities.h>

#include <algorithm>
#include <bit>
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
#include <variant>
#include <vector>

#include "rhino/modeling/traversals.hpp"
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

// --- [MODELS] --------------------------------------------------------------------------

struct Boolean_changed {};

struct Boolean_unchanged {};

struct Boolean_declined {};

struct Edge_counts {
    int active{};
    int naked{};
    int non_manifold{};
};

struct Vertex_scan {
    ankerl::unordered_dense::set<int> incident{};
    ankerl::unordered_dense::set<int> visited{};
    std::vector<int> queue{};
    int active{};
    int isolated{};
    int non_manifold{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

auto perform_edit(const ON_Mesh& mesh, const rhino_mesh_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto& data = edit.data;
    const auto inside = [](int index, int count) static noexcept { return index >= 0 && index < count; };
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
                        return values::require(inside(split.edge, mesh.Topology().TopEdgeCount()) && !parameters.empty()
                                                   && std::ranges::all_of(parameters, [](double parameter) static { return ON_Interval::ZeroToOne.Includes(parameter); }),
                            values::Rhino_error::out_of_range)
                            .and_then([&] { return values::simple_array_of(parameters); });
                    })
                    .and_then([&](const ON_SimpleArray<double>& parameters) { return reshaped([&](ON_Mesh& staged) { return RhinoSplitMeshEdge(&staged, split.edge, parameters); }); });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_weld_edges>) {
                return values::elements_of(data.weld.edges, data.weld.count).and_then([&](std::span<const std::int32_t> edges) {
                    return values::require(!edges.empty() && std::ranges::all_of(edges, std::bind_back(inside, mesh.Topology().TopEdgeCount())), values::Rhino_error::out_of_range)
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
    [](rhino_mesh_boolean_fact_kind kind, const ON_3dPoint& end) static noexcept {
        return rhino_mesh_boolean_fact{.point = std::bit_cast<rhino_point>(end), .first = 0, .second = 0, .kind = kind, .reserved = 0U};
    },
    [](rhino_mesh_boolean_fact_kind kind, ON_2dex pair) static noexcept { return rhino_mesh_boolean_fact{.point = {}, .first = pair.i, .second = pair.j, .kind = kind, .reserved = 0U}; },
    [](rhino_mesh_boolean_fact_kind kind, int output) static noexcept { return rhino_mesh_boolean_fact{.point = {}, .first = output, .second = 0, .kind = kind, .reserved = 0U}; }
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
                            const std::variant<Boolean_changed, Boolean_unchanged, Boolean_declined> outcome = !accepted ? std::variant<Boolean_changed, Boolean_unchanged, Boolean_declined>{Boolean_declined{}}
                                                                                                               : changed ? std::variant<Boolean_changed, Boolean_unchanged, Boolean_declined>{Boolean_changed{}}
                                                                                                                         : Boolean_unchanged{};
                            const auto facts_of = [](rhino_mesh_boolean_fact_kind kind, const auto& found) { return found | std::views::transform(std::bind_front(fact_of, kind)); };
                            const auto contributors = std::views::enumerate(sources) | std::views::transform([](const auto& entry) {
                                const auto& [output, input] = entry;
                                return input | std::views::transform([output](int index) { return fact_of(rhino_mesh_boolean_fact_kind_contributor, ON_2dex{static_cast<int>(output), index}); });
                            }) | std::views::join;
                            const auto status_fact = outcome.visit(values::Overloaded{
                                [](const Boolean_changed&) static noexcept -> std::optional<rhino_mesh_boolean_fact> { return std::nullopt; },
                                [](const Boolean_unchanged&) static noexcept -> std::optional<rhino_mesh_boolean_fact> { return fact_of(rhino_mesh_boolean_fact_kind_unchanged, 0); },
                                [](const Boolean_declined&) static noexcept -> std::optional<rhino_mesh_boolean_fact> { return fact_of(rhino_mesh_boolean_fact_kind_declined, 0); }
                            });
                            const auto facts = std::views::concat(facts_of(rhino_mesh_boolean_fact_kind_open_cut_end, open_cut_ends),
                                                   facts_of(rhino_mesh_boolean_fact_kind_unmerged_pair, unmerged_pairs),
                                                   facts_of(rhino_mesh_boolean_fact_kind_open_result, open_outputs),
                                                   facts_of(rhino_mesh_boolean_fact_kind_failed_pair, failed_pairs),
                                                   status_fact,
                                                   contributors)
                                               | std::ranges::to<std::vector>();
                            values::deliver(receiver, facts);
                            outcome.visit(values::Overloaded{
                                [&](const values::One_of<Boolean_changed, Boolean_unchanged> auto&) { meshes = std::move(made); },
                                [](const Boolean_declined&) static noexcept {}
                            });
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

auto edge_faces(const ON_MeshTopologyEdge& edge) noexcept -> std::span<const int> {
    return edge.m_topfi != nullptr && edge.m_topf_count > 0 ? std::views::counted(edge.m_topfi, edge.m_topf_count) : std::span<const int>{};
}

auto vertex_edges(const ON_MeshTopologyVertex& vertex) noexcept -> std::span<const int> {
    return vertex.m_topei != nullptr && vertex.m_tope_count > 0 ? std::views::counted(vertex.m_topei, vertex.m_tope_count) : std::span<const int>{};
}

auto edge_faces_at(const ON_MeshTopology& topology, int edge_index) noexcept -> std::span<const int> {
    return edge_index >= 0 && edge_index < topology.m_tope.Count() ? edge_faces(topology.m_tope[edge_index]) : std::span<const int>{};
}

auto vertex_fan_manifold(const ON_MeshTopology& topology,
    const ON_MeshTopologyVertex& vertex,
    const ankerl::unordered_dense::set<int>& incident,
    ankerl::unordered_dense::set<int>& visited,
    std::vector<int>& queue) -> bool {
    visited.clear();
    queue.clear();
    const int seed = *incident.begin();
    visited.emplace(seed);
    queue.push_back(seed);
    const auto edges = vertex_edges(vertex);
    drain(queue, [&](int current) {
        auto neighbors = edges
                         | std::views::transform([&topology](int edge_index) { return edge_faces_at(topology, edge_index); })
                         | std::views::filter([current](std::span<const int> attached) { return std::ranges::contains(attached, current); })
                         | std::views::join
                         | std::views::filter([&visited](int neighbor) { return !visited.contains(neighbor); });
        std::ranges::for_each(neighbors, [&](int neighbor) {
            visited.emplace(neighbor);
            queue.push_back(neighbor);
        });
    });
    return queue.size() == incident.size();
}

auto analyze_topology(const ON_Mesh& mesh) -> rhino_mesh_topology {
    const auto& topology = mesh.Topology();
    const int vertex_count = topology.TopVertexCount();
    const int edge_count = topology.TopEdgeCount();
    const int face_count = topology.TopFaceCount();
    const auto edges = std::ranges::fold_left(topology.m_tope, Edge_counts{}, [](Edge_counts held, const ON_MeshTopologyEdge& edge) static noexcept {
        const auto attached = edge_faces(edge).size();
        return Edge_counts{
            .active = held.active + (attached > 0U ? 1 : 0),
            .naked = held.naked + (attached == 1U ? 1 : 0),
            .non_manifold = held.non_manifold + (attached > 2U ? 1 : 0)
        };
    });
    const auto vertices = std::ranges::fold_left(topology.m_topv, Vertex_scan{}, [&topology](Vertex_scan held, const ON_MeshTopologyVertex& vertex) {
        held.incident.clear();
        std::ranges::for_each(
            vertex_edges(vertex) | std::views::transform([&topology](int edge_index) { return edge_faces_at(topology, edge_index); }) | std::views::join,
            [&held](int face_index) { held.incident.emplace(face_index); });
        const bool isolated = held.incident.empty();
        const bool non_manifold = !isolated && !vertex_fan_manifold(topology, vertex, held.incident, held.visited, held.queue);
        held.isolated += isolated ? 1 : 0;
        held.active += isolated ? 0 : 1;
        held.non_manifold += non_manifold ? 1 : 0;
        return held;
    });
    const int components = face_count > 0 ? mesh.GetConnectedComponents(false, true, static_cast<ON_SimpleArray<ON_Mesh*>*>(nullptr)) : 0;
    return rhino_mesh_topology{
        .topology_vertices = vertex_count,
        .topology_edges = edge_count,
        .faces = face_count,
        .naked_edges = edges.naked,
        .non_manifold_edges = edges.non_manifold,
        .non_manifold_vertices = vertices.non_manifold,
        .isolated_vertices = vertices.isolated,
        .components = components,
        .euler_characteristic = vertices.active - edges.active + face_count,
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
            const auto invalid_samples = static_cast<int>(std::ranges::count_if(samples, [](double value) static noexcept { return !ON_IsValid(value); }));
            std::ranges::transform(samples, samples.begin(), [](double value) static noexcept { return ON_IsValid(value) ? value : std::numeric_limits<double>::quiet_NaN(); });
            auto topology = analyze_topology(mesh);
            const bool closed_manifold = topology.faces > 0 && topology.naked_edges == 0 && topology.non_manifold_edges == 0 && topology.non_manifold_vertices == 0;
            const double defect = field == rhino_mesh_field_gaussian && closed_manifold
                ? (ON_IsValid(global_defect) ? global_defect : ON_2PI * static_cast<double>(topology.euler_characteristic))
                : std::numeric_limits<double>::quiet_NaN();
            topology.invalid_samples = invalid_samples;
            topology.total_angle_defect = defect;
            topology.has_total_angle_defect = ON_IsValid(defect);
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
