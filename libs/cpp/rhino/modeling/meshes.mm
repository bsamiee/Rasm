#include "rhino/modeling/meshes.h"

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <opennurbs_plus_meshbooleans_impl.h>
#include <rhinoSdkMeshUtilities.h>

#include <algorithm>
#include <array>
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
#include <vector>

#include "rhino/modeling/results.hpp"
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

struct Edge_counts {
    int active{};
    int naked{};
    int non_manifold{};
};

struct Vertex_fan {
    struct Group {
        int parent;
        std::size_t size{1UZ};
    };

    ankerl::unordered_dense::map<int, Group> groups{};
    std::size_t count{};

    auto root(int face) -> Group& {
        Group& node = groups.at(face);
        if (node.parent == face) {
            return node;
        }
        Group& leader = root(node.parent);
        node.parent = leader.parent;
        return leader;
    }

    auto connect(std::span<const int> faces) -> void {
        std::ranges::for_each(faces, [&](int face) { count += groups.try_emplace(face, Group{.parent = face}).second; });
        std::ranges::for_each(faces | std::views::drop(1), [&](int face) {
            const auto [smaller, larger] = std::ranges::minmax(std::array{&root(faces.front()), &root(face)}, {}, &Group::size);
            larger->size += smaller == larger ? 0UZ : smaller->size;
            smaller->parent = larger->parent;
            count -= smaller != larger;
        });
    }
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
    std::optional<const rhino_rows&> facts,
    std::optional<const rhino_mesh_boolean_observer&> observer) -> std::expected<rhino_mesh_boolean_outcome, values::Rhino_error> {
    ON_3dPointArray open_cut_ends;
    ON_SimpleArray<ON_2dex> unmerged_pairs;
    ON_SimpleArray<int> open_outputs;
    ON_SimpleArray<ON_2dex> failed_pairs;
    ON_ClassArray<ON_SimpleArray<int>> sources;
    Geometry_output<ON_Mesh> made;
    bool changed{};
    values::Cancellation asked{request.cancellation};
    const auto stop = asked.terminator();
    auto* const cancel = stop ? &*stop : nullptr;
    const MxBooleanOptions options{
        .m_open_cut_ends = facts ? &open_cut_ends : nullptr,
        .m_unmerged_output_pairs = facts ? &unmerged_pairs : nullptr,
        .m_open_outputs_of_closed_inputs = facts ? &open_outputs : nullptr,
        .m_failed_input_pairs = facts ? &failed_pairs : nullptr,
        .m_complete_open_cuts = request.completes_open_cuts,
        .m_resolve_self_intersections = request.resolves_self_intersections
    };
    const auto logging =
        observer.and_then([](const rhino_mesh_boolean_observer& held) static { return values::borrowed(held.log).and_then([](const rhino_rows& rows) static { return values::receiver_of(rows); }); });
    ON_wString message;
    std::optional<ON_TextLog> log;
    std::optional<ON_ProgressReporter> progress;
    std::ranges::for_each(logging, [&](const rhino_rows&) { log.emplace(message); });
    if (observer && observer->progress != nullptr) {
        progress.emplace().SetSynchronousProgressCallbackFunction(
            [](ON__UINT_PTR context, double fraction) static noexcept {
                const auto& receiver = *std::bit_cast<const rhino_mesh_boolean_observer*>(context);
                values::contain([&] { receiver.progress(receiver.context, fraction); });
            },
            std::bit_cast<ON__UINT_PTR>(&*observer));
    }
    const auto self_union = [&](double tolerance) {
        return values::require(first.Count() == 1 && (!second || second->Count() == 0), values::Rhino_error::mismatched)
            .and_then([&] { return values::present(first[0], values::Rhino_error::invalid); })
            .and_then([](const ON_Mesh& source) static { return values::require(source.IsClosed() && source.IsValid(), values::Rhino_error::invalid).transform([&] { return std::cref(source); }); })
            .and_then([&](const ON_Mesh& source) {
                std::unique_ptr<ON_Mesh> resolved{MX_MeshBooleanSelfUnion(source, tolerance, cancel, &changed)};
                const auto transfer = [&] {
                    return values::require(made.items.Reserve(1U) && (!facts || sources.Reserve(1U)), values::Rhino_error::out_of_memory)
                        .and_then([&] { return values::each(facts, [&](const rhino_rows&) { return values::assign_range(sources.AppendNew(), std::array{0}); }); })
                        .transform([&] {
                            made.items.Append(resolved.release());
                            changed = true;
                            return true;
                        });
                };
                return resolved ? transfer() : std::expected<bool, values::Rhino_error>{!changed};
            });
    };
    const auto run = [&](double tolerance, const auto... arguments) {
        const auto paired = values::present(second, values::Rhino_error::invalid);
        return values::visit_enumerator(request.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_union>) -> std::expected<bool, values::Rhino_error> {
                    const auto unite = [&](const ON_SimpleArray<const ON_Mesh*>& inputs) { return MX_MeshMeshBooleanUnion(inputs, tolerance, arguments...); };
                    return second ? values::simple_array_of(std::views::concat(first, *second)).transform(unite) : std::expected<bool, values::Rhino_error>{unite(first)};
                },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_intersection>) {
                    return paired.transform([&](const auto& other) { return MX_MeshMeshBooleanIntersection(first, other.get(), tolerance, arguments...); });
                },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_difference>) {
                    return paired.transform([&](const auto& other) { return MX_MeshMeshBooleanDifference(first, other.get(), tolerance, arguments...); });
                },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_split>) {
                    return paired.transform([&](const auto& other) { return MX_MeshMeshBooleanSplit(first, other.get(), tolerance, arguments...); });
                },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_self_union>) { return self_union(tolerance); }
            });
    };
    const auto operate = [&](double tolerance, double overlap) {
        return values::require(!asked.requested(), values::Rhino_error::declined).and_then([&] {
            return run(tolerance, overlap, &changed, std::ref(made.items), nullptr, nullptr, log ? &*log : nullptr, cancel, progress ? &*progress : nullptr, facts ? &sources : nullptr, &options);
        });
    };
    const auto publish = [&](bool accepted) {
        const auto input_count = first.UnsignedCount() + (second ? second->UnsignedCount() : 0U);
        const auto contributor = [input_count](int index) { return index >= 0 && std::cmp_less(index, input_count); };
        const auto outcome = !accepted ? rhino_mesh_boolean_outcome_declined : changed ? rhino_mesh_boolean_outcome_changed : rhino_mesh_boolean_outcome_unchanged;
        const auto collect = [&](const rhino_rows&) {
            return values::require(!accepted || ((!changed || sources.Count() == made.items.Count()) && std::ranges::all_of(sources | std::views::join, contributor)), values::Rhino_error::failed)
                .transform([&] {
                    const auto facts_of = [](rhino_mesh_boolean_fact_kind kind, const auto& found) static { return found | std::views::transform(std::bind_front(fact_of, kind)); };
                    const auto status = accepted && changed ? std::nullopt : std::optional{fact_of(accepted ? rhino_mesh_boolean_fact_kind_unchanged : rhino_mesh_boolean_fact_kind_declined, 0)};
                    auto contributors = std::views::enumerate(sources | std::views::take(accepted ? sources.Count() : 0)) | std::views::transform([](const auto& entry) static {
                        const auto& [output, input] = entry;
                        return input | std::views::transform([output](int index) { return fact_of(rhino_mesh_boolean_fact_kind_contributor, ON_2dex{static_cast<int>(output), index}); });
                    }) | std::views::join;
                    return std::views::concat(facts_of(rhino_mesh_boolean_fact_kind_open_cut_end, open_cut_ends),
                               facts_of(rhino_mesh_boolean_fact_kind_unmerged_pair, unmerged_pairs) | std::views::take(accepted ? unmerged_pairs.Count() : 0),
                               facts_of(rhino_mesh_boolean_fact_kind_open_result, open_outputs) | std::views::take(accepted ? open_outputs.Count() : 0),
                               facts_of(rhino_mesh_boolean_fact_kind_failed_pair, failed_pairs),
                               status,
                               std::move(contributors))
                           | std::ranges::to<std::vector>();
                });
        };
        values::Text_rows text;
        return values::require(!asked.requested(), values::Rhino_error::declined).and_then([&] {
            return values::build_from(
                [&](const auto& statements, std::optional<rhino_text> notes) {
                    return values::require(!asked.requested(), values::Rhino_error::declined)
                        .transform([&] {
                            std::ranges::for_each(statements, [&](const auto& rows) { values::deliver(*facts, rows); });
                            std::ranges::for_each(notes, [&](rhino_text body) { values::deliver(*logging, std::array{body}); });
                        })
                        .and_then([&] { return values::require(!asked.requested(), values::Rhino_error::declined); })
                        .and_then([&] { return accepted ? made.transfer(meshes) : std::expected<void, values::Rhino_error>{}; })
                        .transform([outcome] { return outcome; });
                },
                values::decode_optional(facts, collect),
                values::decode_optional(logging, [&](const rhino_rows&) { return text.try_view(message); }));
        });
    };
    return values::build_from(operate, values::positive(request.tolerance), values::valid(request.overlap_tolerance).and_then([](double overlap) static {
        return values::require(overlap >= 0.0, values::Rhino_error::out_of_range).transform([overlap] { return overlap; });
    })).and_then(publish);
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

auto analyze_topology(const ON_Mesh& mesh, bool include_components) -> rhino_mesh_topology {
    const auto& topology = mesh.Topology();
    const int vertex_count = topology.TopVertexCount();
    const int edge_count = topology.TopEdgeCount();
    const int face_count = topology.TopFaceCount();
    const auto edges = std::ranges::fold_left(topology.m_tope, Edge_counts{}, [](Edge_counts held, const ON_MeshTopologyEdge& edge) static noexcept {
        const auto attached = edge_faces(edge).size();
        return Edge_counts{.active = held.active + (attached > 0U ? 1 : 0), .naked = held.naked + (attached == 1U ? 1 : 0), .non_manifold = held.non_manifold + (attached > 2U ? 1 : 0)};
    });
    Vertex_fan fan;
    int isolated{};
    int non_manifold{};
    std::ranges::for_each(topology.m_topv, [&](const ON_MeshTopologyVertex& vertex) {
        fan.groups.clear();
        fan.count = 0U;
        auto incident = vertex_edges(vertex) | std::views::filter([edge_count](int index) { return index >= 0 && index < edge_count; });
        const auto fans = std::ranges::fold_left(incident, Edge_counts{}, [&](Edge_counts counts, int edge) {
            const auto adjacent = edge_faces(topology.m_tope[edge]);
            fan.connect(adjacent);
            counts.naked += adjacent.size() == 1U;
            counts.non_manifold += adjacent.size() > 2U;
            return counts;
        });
        isolated += fan.count == 0U;
        non_manifold += fan.count > 1U || fans.non_manifold > 0 || fans.naked > 2;
    });
    const int components = include_components && face_count > 0 ? mesh.GetConnectedComponents(false, true, static_cast<ON_SimpleArray<ON_Mesh*>*>(nullptr)) : 0;
    return rhino_mesh_topology{
        .topology_vertices = vertex_count,
        .topology_edges = edge_count,
        .faces = face_count,
        .naked_edges = edges.naked,
        .non_manifold_edges = edges.non_manifold,
        .non_manifold_vertices = non_manifold,
        .isolated_vertices = isolated,
        .components = components,
        .euler_characteristic = vertex_count - isolated - edges.active + face_count,
        .invalid_samples = 0,
        .total_angle_defect = std::numeric_limits<double>::quiet_NaN(),
        .has_total_angle_defect = false,
        .reserved = {}
    };
}

auto field_of(const ON_Mesh& mesh, rhino_mesh_field field, ON_SimpleArray<double>& result, bool diagnose) -> std::expected<rhino_mesh_topology, values::Rhino_error> {
    ON_SimpleArray<double> samples;
    const auto accepted = [](bool answered) static { return values::require(answered, values::Rhino_error::declined); };
    const auto voronoi = [&](bool by_topology) {
        return values::require(mesh.QuadCount() == 0, values::Rhino_error::mismatched).and_then([&] { return accepted(MeshVoronoiAreas(mesh, samples, by_topology)); });
    };
    return values::visit_enumerator(field,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_mesh_field_voronoi>) { return voronoi(false); },
            [&](magic_enum::enum_constant<rhino_mesh_field_topology_voronoi>) { return voronoi(true); },
            [&](magic_enum::enum_constant<rhino_mesh_field_gaussian>) { return accepted(RhinoDiscreteGaussianMeshCurvature(mesh, samples)); },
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
            auto topology = diagnose || field == rhino_mesh_field_gaussian ? analyze_topology(mesh, diagnose) : rhino_mesh_topology{};
            std::ranges::for_each(samples, [&](double& value) {
                const bool invalid = !ON_IsValid(value);
                topology.invalid_samples += invalid;
                value = invalid ? std::numeric_limits<double>::quiet_NaN() : value;
            });
            const bool closed_manifold = topology.faces > 0 && topology.naked_edges == 0 && topology.non_manifold_edges == 0 && topology.non_manifold_vertices == 0;
            const double defect = field == rhino_mesh_field_gaussian && closed_manifold ? ON_2PI * static_cast<double>(topology.euler_characteristic) : std::numeric_limits<double>::quiet_NaN();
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
    rhino_mesh_boolean_outcome outcome{};
    return values::receiver_of(facts) ? rhino_mesh_boolean_create_reported(first, second, boolean, meshes, &facts, nullptr, &outcome) : rhino_status_invalid;
}

extern "C" rhino_status rhino_mesh_boolean_create_reported(const void* first,
    const void* _Nullable second,
    const rhino_mesh_boolean* boolean,
    void* meshes,
    const rhino_rows* _Nullable facts,
    const rhino_mesh_boolean_observer* _Nullable observer,
    rhino_mesh_boolean_outcome* outcome) noexcept {
    return values::boundary(
        values::borrowed(outcome),
        [=](const ON_SimpleArray<const ON_Mesh*>& inputs, const rhino_mesh_boolean& request, ON_SimpleArray<ON_Mesh*>& results) {
            const auto receiver = values::borrowed(facts).and_then([](const rhino_rows& rows) static { return values::receiver_of(rows); });
            return combine(inputs, values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(second)), request, results, receiver, values::borrowed(observer));
        },
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(first)),
        values::borrowed(boolean),
        values::borrowed(static_cast<ON_SimpleArray<ON_Mesh*>*>(meshes)));
}

// --- [FIELDS]

extern "C" rhino_status rhino_mesh_field_read(const void* mesh, rhino_mesh_field field, void* vertex_values, double* total_angle_defect) noexcept {
    return values::boundary(
        values::borrowed(total_angle_defect),
        [=](ON_SimpleArray<double>& out) {
            return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return field_of(source, field, out, false); }).transform([](const rhino_mesh_topology& data) static noexcept {
                return data.total_angle_defect;
            });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(vertex_values)));
}

extern "C" rhino_status rhino_mesh_field_read_diagnosed(const void* mesh, rhino_mesh_field field, void* vertex_values, rhino_mesh_topology* topology) noexcept {
    return values::boundary(
        values::borrowed(topology),
        [=](ON_SimpleArray<double>& out) { return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return field_of(source, field, out, true); }); },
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
