#include "meshes.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <opennurbs_plus_meshbooleans_impl.h>
#include <rhinoSdkMeshUtilities.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "results.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Geometry>
struct Edge_slider {
    Geometry geometry;
    std::conditional_t<std::same_as<Geometry, ON_Mesh>, RhinoMeshEdgeSlider, RhinoSubDEdgeSlider> slider;

    Edge_slider(std::reference_wrapper<const Geometry> source, const ON_SimpleArray<std::int32_t>& edges, const ON_SimpleArray<std::int32_t>& vertices, double minimum)
        : geometry{source.get()}, slider{geometry, edges, vertices, minimum} {
        Geometry primed;
        static_cast<void>(slider.Slide(primed, true, true, 0.0, 0.0));
    }

    Edge_slider(Edge_slider&&) = delete("the slider refers to its geometry");
    auto operator=(Edge_slider&&) -> Edge_slider& = delete("the slider refers to its geometry");

    auto slide(rhino_edge_slide by, std::optional<ON_3dPoint> toward) -> std::expected<rhino_edge_slide_result, rhino::values::Rhino_error> {
        const auto apply = [&](rhino_edge_slide_result to) {
            return rhino::values::require(ON_IsValid(to.amount) && by.smoothness >= 0.0 && by.smoothness <= 1.0, rhino::values::Rhino_error::out_of_range).and_then([&] {
                return rhino::values::modify(std::make_unique<Geometry>(), [&](Geometry& slid) {
                    return slider.Slide(slid, by.across, by.absolute, to.amount, by.smoothness);
                }).transform([to](std::unique_ptr<ON_Geometry> slid) { return rhino_edge_slide_result{.point = to.point, .amount = to.amount, .geometry = slid.release()}; });
            });
        };
        const auto follow = [&](const ON_3dPoint& point) {
            bool positive{};
            double length{};
            double offset{};
            const ON_3dPoint closest = slider.ClosestPickPoint(point, by.across, positive, length, offset);
            return rhino::values::require(closest.IsValid() && ON_IsValid(offset) && (by.absolute || (length > 0.0 && ON_IsValid(length))), rhino::values::Rhino_error::declined).and_then([&] {
                return apply({.point = std::bit_cast<rhino_point>(closest), .amount = std::copysign(by.absolute ? offset : offset / length, positive ? 1.0 : -1.0), .geometry = nullptr});
            });
        };
        return toward ? follow(*toward) : apply({.point = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint), .amount = by.amount, .geometry = nullptr});
    }
};

}

struct rhino_edge_slider final : std::variant<Edge_slider<ON_Mesh>, Edge_slider<ON_SubD>> {
    using variant::variant;
};

namespace rhino::modeling {

namespace {

struct Boolean_output {
    Geometry_output<ON_Mesh> meshes{};
    ON_ClassArray<ON_SimpleArray<int>> sources{};
    ON_SimpleArray<int> open{};
    ON_3dPointArray open_cut_ends{};
    ON_SimpleArray<ON_2dex> unmerged_pairs{};
    ON_SimpleArray<ON_2dex> failed_pairs{};
    ON_wString log{};
    bool changed{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

auto perform_edit(const ON_Mesh& mesh, const rhino_mesh_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto& data = edit.data;
    const auto inside = [](int index, int count) static noexcept { return index >= 0 && index < count; };
    const auto edited = [&mesh](std::predicate<ON_Mesh&> auto change) { return values::modify(std::make_unique<ON_Mesh>(mesh), change); };
    const auto reshaped = [&edited](std::predicate<ON_Mesh&> auto change) { return edited([&change](ON_Mesh& staged) { return std::invoke(change, staged) && staged.IsValid(); }); };
    return values::visit_enumerator(edit.kind,
        Overloaded{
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
                const auto& [parameters, count, edge, _] = data.split;
                return values::elements_of(parameters, count)
                    .and_then([&](std::span<const double> positions) {
                        return values::require(inside(edge, mesh.Topology().TopEdgeCount()) && !positions.empty()
                                                   && std::ranges::all_of(positions, [](double position) static { return ON_Interval::ZeroToOne.Includes(position); }),
                            values::Rhino_error::out_of_range)
                            .and_then([&] { return values::simple_array_of(positions); });
                    })
                    .and_then([&](const ON_SimpleArray<double>& positions) { return reshaped([&](ON_Mesh& staged) { return RhinoSplitMeshEdge(&staged, edge, positions); }); });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_weld_edges>) {
                return values::elements_of(data.weld.edges, data.weld.count).and_then([&](std::span<const std::int32_t> edges) {
                    return values::require(!edges.empty() && std::ranges::all_of(edges, std::bind_back(inside, mesh.Topology().TopEdgeCount())), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::simple_array_of(edges); })
                        .and_then([&](const ON_SimpleArray<int>& welded) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoWeldMeshEdges(mesh, welded)}); });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_fill_attributes>) {
                const auto& [attributes, cached_texture_coordinates, color] = data.fill;
                const auto fills = [&attributes](rhino_mesh_attribute_flags attribute) { return magic_enum::enum_flags_test(attributes, attribute); };
                return values::all(values::flag_set_of(attributes), values::require(cached_texture_coordinates >= 0, values::Rhino_error::out_of_range)).and_then([&] {
                    return edited([&](ON_Mesh& staged) {
                        RhinoMeshAddMissingVertexAttributes(staged,
                            fills(rhino_mesh_attribute_flags_normals),
                            fills(rhino_mesh_attribute_flags_texture_coordinates),
                            fills(rhino_mesh_attribute_flags_colors),
                            fills(rhino_mesh_attribute_flags_curvatures),
                            cached_texture_coordinates,
                            values::color_of(color));
                        return true;
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_compute_curvature>) {
                return edited([&data](ON_Mesh& staged) { return RhinoComputePrincipalMeshCurvatures(staged, data.uses_laplacian); });
            }
        });
}

}

extern "C" rhino_status rhino_mesh_edit_apply(const void* mesh, const rhino_mesh_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        borrowed(result),
        [mesh](const rhino_mesh_edit& request) { return piece_of<ON_Mesh>(mesh).and_then([&request](const ON_Mesh& source) { return perform_edit(source, request); }); },
        borrowed(edit));
}

// --- [JOINS]

extern "C" rhino_status rhino_meshes_join(
    const void* _Nonnull const* _Nullable meshes, size_t count, const rhino_color* _Nullable missing_colors, size_t color_count, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(borrowed(result), [=] {
        return values::build_from(
            [](const ON_SimpleArray<const ON_Mesh*>& sources, const ON_SimpleArray<ON_Color>& defaults) static {
                return values::require(defaults.Count() <= sources.Count(), values::Rhino_error::mismatched).and_then([&] {
                    return values::modify(std::make_unique<ON_Mesh>(),
                        [&](ON_Mesh& joined) { return RhinoJoinMeshesPreservingVertexAttributes(sources, joined, defaults.Count() == 0 ? nullptr : &defaults) && joined.IsValid(); });
                });
            },
            pieces_of<ON_Mesh>(meshes, count),
            values::elements_of(missing_colors, color_count).and_then([](std::span<const rhino_color> colors) static { return values::simple_array_of(colors, values::color_of); }));
    });
}

// --- [BOOLEANS]

namespace {

auto combine(const ON_SimpleArray<const ON_Mesh*>& first,
    const ON_SimpleArray<const ON_Mesh*>& second,
    const rhino_mesh_boolean& request,
    const MxBooleanOptions& options,
    values::Cancellation& cancellation,
    std::optional<ON_TextLog&> log,
    Boolean_output& output) -> std::expected<bool, values::Rhino_error> {
    const auto stop = cancellation.terminator();
    auto* const cancel = stop ? &*stop : nullptr;
    ON_ProgressReporter reporter;
    reporter.SetSynchronousProgressCallbackFunction(
        [](ON__UINT_PTR context, double fraction) static noexcept {
            const auto& progress = *std::bit_cast<const rhino_progress*>(context);
            values::contain([&] { progress.report(progress.context, fraction); });
        },
        std::bit_cast<ON__UINT_PTR>(&request.progress));
    const auto run = [&](auto operation) {
        return operation(request.tolerance,
            request.overlap_tolerance,
            &output.changed,
            std::ref(output.meshes.items),
            nullptr,
            nullptr,
            log ? &*log : nullptr,
            cancel,
            request.progress.report == nullptr ? nullptr : &reporter,
            &output.sources,
            &options);
    };
    const auto pair = [&](auto operation) { return values::require(second.Count() > 0, values::Rhino_error::invalid).transform([&] { return run(operation); }); };
    return values::visit_enumerator(request.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_union>) {
                return values::simple_array_of(std::views::concat(first, second)).transform([&](const ON_SimpleArray<const ON_Mesh*>& all) {
                    return run([&all](auto... arguments) { return MX_MeshMeshBooleanUnion(all, arguments...); });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_intersection>) { return pair([&](auto... arguments) { return MX_MeshMeshBooleanIntersection(first, second, arguments...); }); },
            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_difference>) { return pair([&](auto... arguments) { return MX_MeshMeshBooleanDifference(first, second, arguments...); }); },
            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_split>) { return pair([&](auto... arguments) { return MX_MeshMeshBooleanSplit(first, second, arguments...); }); },
            [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_self_union>) {
                return values::require(first.Count() == 1 && second.Count() == 0, values::Rhino_error::mismatched)
                    .and_then([&] { return values::require(first[0]->IsClosed() && first[0]->IsValid(), values::Rhino_error::invalid); })
                    .and_then([&] { return values::assign_range(output.sources.AppendNew(), std::array{0}); })
                    .transform([&] {
                        const auto resolved = borrowed(MX_MeshBooleanSelfUnion(*first[0], request.tolerance, cancel, &output.changed));
                        const bool accepted = resolved || !output.changed;
                        output.changed = output.changed || resolved;
                        std::ranges::for_each(resolved, [&output](ON_Mesh& mesh) { output.meshes.items.Append(&mesh); });
                        return accepted;
                    });
            }
        });
}

auto facts_of(const Boolean_output& output, bool accepted) -> std::vector<rhino_mesh_boolean_fact> {
    const auto end = [](const ON_3dPoint& at) static {
        return rhino_mesh_boolean_fact{.point = std::bit_cast<rhino_point>(at), .first = 0, .second = 0, .kind = rhino_mesh_boolean_fact_kind_open_cut_end, .reserved = 0U};
    };
    const auto pair = [](rhino_mesh_boolean_fact_kind kind, ON_2dex indices) static {
        return rhino_mesh_boolean_fact{.point = {}, .first = indices.i, .second = indices.j, .kind = kind, .reserved = 0U};
    };
    return std::views::concat(output.open_cut_ends | std::views::transform(end),
               output.unmerged_pairs | std::views::take(accepted ? output.unmerged_pairs.Count() : 0) | std::views::transform(std::bind_front(pair, rhino_mesh_boolean_fact_kind_unmerged_pair)),
               output.failed_pairs | std::views::transform(std::bind_front(pair, rhino_mesh_boolean_fact_kind_failed_pair)))
           | std::ranges::to<std::vector>();
}

auto deliver_meshes(Boolean_output& output, bool accepted, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    auto meshes = accepted ? output.meshes.take() : std::vector<std::unique_ptr<ON_Mesh>>{};
    const auto rows = std::views::indices(static_cast<int>(meshes.size())) | std::views::transform([&output](int index) {
        const auto sources = borrowed(output.sources.At(index));
        return rhino_mesh_boolean_result{
            .sources = sources ? sources->Array() : nullptr, .source_count = sources ? sources->UnsignedCount() : 0U, .open = std::ranges::contains(output.open, index), .reserved = {}
        };
    }) | std::ranges::to<std::vector>();
    return values::deliver(receiver, rows, std::span{meshes});
}

auto create_boolean(const ON_SimpleArray<const ON_Mesh*>& first,
    const ON_SimpleArray<const ON_Mesh*>& second,
    const rhino_mesh_boolean& request,
    const rhino_rows& meshes,
    std::optional<const rhino_rows&> facts,
    std::optional<const rhino_rows&> notes) -> std::expected<rhino_mesh_boolean_outcome, values::Rhino_error> {
    values::Cancellation cancellation{request.cancellation};
    const auto active = [&cancellation] { return values::require(!cancellation.requested(), values::Rhino_error::declined); };
    Boolean_output output;
    const MxBooleanOptions options{
        .m_open_cut_ends = facts ? &output.open_cut_ends : nullptr,
        .m_unmerged_output_pairs = facts ? &output.unmerged_pairs : nullptr,
        .m_open_outputs_of_closed_inputs = &output.open,
        .m_failed_input_pairs = facts ? &output.failed_pairs : nullptr,
        .m_complete_open_cuts = request.completes_open_cuts,
        .m_resolve_self_intersections = request.resolves_self_intersections
    };
    auto log = notes ? std::optional<ON_TextLog>{std::in_place, output.log} : std::nullopt;
    const auto publish = [&](bool accepted) {
        const auto outcome = !accepted ? rhino_mesh_boolean_outcome_declined : output.changed ? rhino_mesh_boolean_outcome_changed : rhino_mesh_boolean_outcome_unchanged;
        values::Text_rows text;
        return values::require(outcome != rhino_mesh_boolean_outcome_changed || output.sources.Count() == output.meshes.items.Count(), values::Rhino_error::failed)
            .and_then([&] { return values::decode_optional(notes, [&](const rhino_rows&) { return text.try_view(output.log); }); })
            .and_then([&](std::optional<rhino_text> body) {
                std::ranges::for_each(facts, [&](const rhino_rows& receiver) { values::deliver(receiver, facts_of(output, accepted)); });
                std::ranges::for_each(body, [&notes](const rhino_text& held) { values::deliver(*notes, std::array{held}); });
                return deliver_meshes(output, accepted, meshes);
            })
            .transform([outcome] { return outcome; });
    };
    return values::all(values::positive(request.tolerance), values::require(ON_IsValid(request.overlap_tolerance) && request.overlap_tolerance >= 0.0, values::Rhino_error::out_of_range))
        .and_then(active)
        .and_then([&] { return combine(first, second, request, options, cancellation, log ? std::optional<ON_TextLog&>{*log} : std::nullopt, output); })
        .and_then([&](bool accepted) { return active().and_then([&] { return publish(accepted); }); });
}

}

extern "C" rhino_status rhino_mesh_boolean_create(const rhino_mesh_boolean* boolean, rhino_mesh_boolean_outcome* outcome, rhino_rows meshes, rhino_rows facts, rhino_rows log) noexcept {
    return values::boundary(
        borrowed(outcome),
        [&](const rhino_mesh_boolean& request, const rhino_rows& receiver) {
            return values::build_from(
                [&](const ON_SimpleArray<const ON_Mesh*>& first, const ON_SimpleArray<const ON_Mesh*>& second) {
                    return create_boolean(first, second, request, receiver, values::receiver_of(facts), values::receiver_of(log));
                },
                pieces_of<ON_Mesh>(request.first, request.first_count),
                pieces_of<ON_Mesh>(request.second, request.second_count));
        },
        borrowed(boolean),
        values::receiver_of(meshes));
}

// --- [FIELDS]

namespace {

auto deliver_samples(ON_SimpleArray<double>& samples, int count, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values::require(samples.Count() == count, values::Rhino_error::mismatched).transform([&] {
        std::ranges::replace_if(samples, [](double sample) static { return !ON_IsValid(sample); }, std::numeric_limits<double>::quiet_NaN());
        values::deliver(receiver, samples);
    });
}

auto read_field(const ON_Mesh& mesh, rhino_mesh_field field, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<double> samples;
    const auto computed = [&](bool (*compute)(const ON_Mesh&, ON_SimpleArray<double>&)) { return values::require(compute(mesh, samples), values::Rhino_error::declined); };
    const auto voronoi = [&](bool by_topology) {
        return values::require(mesh.QuadCount() == 0, values::Rhino_error::mismatched).and_then([&] {
            return values::require(MeshVoronoiAreas(mesh, samples, by_topology), values::Rhino_error::declined);
        });
    };
    return values::visit_enumerator(field,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_mesh_field_voronoi>) { return voronoi(false); },
            [&](magic_enum::enum_constant<rhino_mesh_field_topology_voronoi>) { return voronoi(true); },
            [&](magic_enum::enum_constant<rhino_mesh_field_gaussian>) { return computed(RhinoDiscreteGaussianMeshCurvature); },
            [&](magic_enum::enum_constant<rhino_mesh_field_gaussian_boundary>) { return computed(RhinoDiscreteGaussianMeshCurvatureIncludingNaked); },
            [&](magic_enum::enum_constant<rhino_mesh_field_dihedral_mean>) { return computed(RhinoDihedralMeanMeshCurvature); },
            [&](magic_enum::enum_constant<rhino_mesh_field_dihedral_mean_boundary>) { return computed(RhinoDihedralMeanMeshCurvatureIncludingNaked); },
            [&](magic_enum::enum_constant<rhino_mesh_field_laplacian_mean>) { return computed(RhinoLaplacianMeanMeshCurvature); }
        })
        .and_then([&] { return deliver_samples(samples, field == rhino_mesh_field_topology_voronoi ? mesh.Topology().TopVertexCount() : mesh.VertexCount(), receiver); });
}

auto read_laplacian(const ON_Mesh& mesh, std::span<const double> field, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const auto count = mesh.Topology().TopVertexCount();
    return values::require(std::cmp_equal(field.size(), count) && std::ranges::all_of(field, [](double value) static { return ON_IsValid(value); }), values::Rhino_error::mismatched)
        .and_then([field] { return values::simple_array_of(field); })
        .and_then([&](ON_SimpleArray<double> samples) {
            return values::require(RhinoApplyTopologyLaplacianToScalar(mesh, samples), values::Rhino_error::declined).and_then([&] { return deliver_samples(samples, count, receiver); });
        });
}

}

extern "C" rhino_status rhino_mesh_field_read(const void* mesh, rhino_mesh_field field, rhino_rows samples) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) { return piece_of<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return read_field(source, field, receiver); }); }, values::receiver_of(samples));
}

extern "C" rhino_status rhino_mesh_laplacian_read(const void* mesh, const double* _Nullable input, size_t count, rhino_rows samples) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) { return values::build_from(std::bind_back(read_laplacian, std::cref(receiver)), piece_of<ON_Mesh>(mesh), values::elements_of(input, count)); },
        values::receiver_of(samples));
}

// --- [PROXIMITY]

namespace {

auto locate(const ON_Mesh& mesh, rhino_mesh_location& location) -> std::expected<ON_3dPoint, values::Rhino_error> {
    return values::present(mesh.m_F.At(location.face), values::Rhino_error::failed).and_then([&](const ON_MeshFace& facet) {
        const auto& [first, second, third, fourth] = facet.vi;
        const auto point = ON_3dSimplex{mesh.Vertex(first), mesh.Vertex(second), mesh.Vertex(third), mesh.Vertex(fourth)}.Evaluate(std::data(location.weights));
        return values::require(point.IsValid(), values::Rhino_error::failed).transform([&] {
            location.point = std::bit_cast<rhino_point>(point);
            return point;
        });
    });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rhino_mesh_proximity, values::Rhino_error> {
    rhino_mesh_proximity found{};
    const bool unbounded = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE);
    return values::require((unbounded || (ON_IsValid(limit) && limit >= 0.0)) && first.IsNotEmpty() && second.IsNotEmpty() && first.IsValid() && second.IsValid(), values::Rhino_error::invalid)
        .and_then([&] {
            const auto first_box = first.BoundingBox();
            const auto second_box = second.BoundingBox();
            const auto widest = std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0);
            const auto radius = std::nextafter(std::min(unbounded ? first_box.MaximumDistanceTo(second_box) : limit, widest), widest);
            return values::require((unbounded || !first_box.IsFartherThan(radius, second_box))
                                       && ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &found.a.face, std::data(found.a.weights), &found.b.face, std::data(found.b.weights)),
                values::Rhino_error::declined);
        })
        .and_then([&] {
            return values::build_from(
                [&](const ON_3dPoint& on_first, const ON_3dPoint& on_second) {
                    return values::require(unbounded || on_first.DistanceTo(on_second) <= limit, values::Rhino_error::declined).transform([&found] { return found; });
                },
                locate(first, found.a),
                locate(second, found.b));
        });
}

auto build_tree(const ON_Geometry& geometry, values::Cancellation& cancellation) -> std::expected<bool, values::Rhino_error> {
    const auto stop = cancellation.terminator();
    auto* const cancel = stop ? &*stop : nullptr;
    return values::as<ON_Mesh>(geometry)
        .transform([cancel](const ON_Mesh& mesh) { return mesh.MeshTree(true, cancel) != nullptr; })
        .or_else([&](values::Rhino_error) { return values::as<ON_Curve>(geometry).transform([](const ON_Curve& curve) static { return curve.SharedCurveTree() != nullptr; }); })
        .or_else([&](values::Rhino_error) { return values::as<ON_Surface>(geometry).transform([](const ON_Surface& surface) static { return surface.SharedSurfaceTree() != nullptr; }); });
}

}

extern "C" rhino_status rhino_meshes_closest_points_read(const void* first, const void* second, double limit, bool threaded, rhino_mesh_proximity* pair) noexcept {
    return values::boundary(borrowed(pair), [=] {
        return values::build_from([&](const ON_Mesh& mesh_a, const ON_Mesh& mesh_b) { return closest(mesh_a, mesh_b, limit, threaded); }, piece_of<ON_Mesh>(first), piece_of<ON_Mesh>(second));
    });
}

extern "C" rhino_status rhino_search_tree_build(const void* geometry, rhino_cancellation cancellation) noexcept {
    return values::boundary([=] {
        values::Cancellation asked{cancellation};
        const auto active = [&asked](bool built) { return values::require(built && !asked.requested(), values::Rhino_error::declined); };
        return piece_of<ON_Geometry>(geometry).and_then([&](const ON_Geometry& lent) { return active(true).and_then([&] { return build_tree(lent, asked); }); }).and_then(active);
    });
}

// --- [EDGE_SLIDING]

namespace {

auto has_components(const ON_Mesh& mesh, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    const ON_MeshTopology& topology = mesh.Topology();
    const auto below = [](int count) { return [count](std::int32_t index) { return index >= 0 && index < count; }; };
    return std::ranges::all_of(edges, below(topology.TopEdgeCount())) && std::ranges::all_of(vertices, below(topology.TopVertexCount()));
}

auto has_components(const ON_SubD& subd, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    return std::ranges::all_of(edges, [&subd](std::int32_t id) { return id > 0 && subd.EdgeFromId(static_cast<std::uint32_t>(id)) != nullptr; })
           && std::ranges::all_of(vertices, [&subd](std::int32_t id) { return id > 0 && subd.VertexFromId(static_cast<std::uint32_t>(id)) != nullptr; });
}

auto create_slider(const ON_Geometry& geometry, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rhino_edge_slider>, values::Rhino_error> {
    const auto create = [&]<typename Geometry>(std::reference_wrapper<const Geometry> source) {
        const auto build = [&](const ON_SimpleArray<std::int32_t>& edge_ids, const ON_SimpleArray<std::int32_t>& vertex_ids) {
            return std::make_unique<rhino_edge_slider>(std::in_place_type<Edge_slider<Geometry>>, source, edge_ids, vertex_ids, minimum_edge_length);
        };
        return values::require(has_components(source.get(), edges, vertices), values::Rhino_error::out_of_range).and_then([&] {
            return values::build_from(build, values::simple_array_of(edges), values::simple_array_of(vertices));
        });
    };
    return values::require(
        minimum_edge_length >= 0.0 && (!edges.empty() || !vertices.empty()) && std::in_range<int>(edges.size()) && std::in_range<int>(vertices.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            const auto mesh = values::as<ON_Mesh>(geometry);
            return mesh ? mesh.and_then(create) : values::as<ON_SubD>(geometry).and_then(create);
        });
}

}

extern "C" rhino_status rhino_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rhino_edge_slider* _Nullable* _Nonnull slider) noexcept {
    return values::boundary(borrowed(slider), [geometry, edges, edge_count, vertices, vertex_count, minimum_edge_length] {
        return values::require_main_thread().and_then([&] {
            return values::build_from(
                create_slider, values::as<ON_Geometry>(geometry), values::elements_of(edges, edge_count), values::elements_of(vertices, vertex_count), values::valid(minimum_edge_length));
        });
    });
}

extern "C" void rhino_edge_slider_destroy(rhino_edge_slider* _Nullable slider) noexcept { values::Release_on_main_thread<rhino_edge_slider>{}(slider); }

extern "C" rhino_status rhino_edge_slider_slide(rhino_edge_slider* slider, rhino_edge_slide slide, const rhino_point* _Nullable toward, rhino_edge_slide_result* result) noexcept {
    return values::boundary(
        borrowed(result),
        [slide, toward](rhino_edge_slider& held) {
            return values::require_main_thread().and_then([toward] { return values::decode_optional(borrowed(toward), values::point_of); }).and_then([&](std::optional<ON_3dPoint> at) {
                return held.visit([&](auto& active) { return active.slide(slide, at); });
            });
        },
        borrowed(slider));
}

}
