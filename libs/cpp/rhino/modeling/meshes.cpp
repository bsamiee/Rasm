#include "meshes.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <opennurbs_plus_meshbooleans_impl.h>
#include <rhinoSdkMeshUtilities.h>

#include <algorithm>
#include <array>
#include <atomic>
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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "results.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::iterate;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;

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
            return require(ON_IsValid(to.amount) && by.smoothness >= 0.0 && by.smoothness <= 1.0, rhino::values::Rhino_error::out_of_range).and_then([&] {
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
            return require(closest.IsValid() && ON_IsValid(offset) && (by.absolute || (length > 0.0 && ON_IsValid(length))), rhino::values::Rhino_error::declined).and_then([&] {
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
                return require(inside(vertex, count) && (into == -1 || inside(into, count)) && vertex != into, values::Rhino_error::out_of_range).and_then([&] {
                    return reshaped([&](ON_Mesh& staged) { return RhinoCollapseMeshVertex(staged, vertex, into); });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_collapse_face>) {
                return require(inside(data.face, mesh.FaceCount()), values::Rhino_error::out_of_range).and_then([&] {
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
                        return require(inside(edge, mesh.Topology().TopEdgeCount()) && !positions.empty()
                                           && std::ranges::all_of(positions, [](double position) static { return ON_Interval::ZeroToOne.Includes(position); }),
                            values::Rhino_error::out_of_range)
                            .and_then([&] { return values::simple_array_of(positions); });
                    })
                    .and_then([&](const ON_SimpleArray<double>& positions) { return reshaped([&](ON_Mesh& staged) { return RhinoSplitMeshEdge(&staged, edge, positions); }); });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_weld_edges>) {
                return values::elements_of(data.weld.edges, data.weld.count).and_then([&](std::span<const std::int32_t> edges) {
                    return require(!edges.empty() && std::ranges::all_of(edges, std::bind_back(inside, mesh.Topology().TopEdgeCount())), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::simple_array_of(edges); })
                        .and_then([&](const ON_SimpleArray<int>& welded) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoWeldMeshEdges(mesh, welded)}); });
                });
            },
            [&](magic_enum::enum_constant<rhino_mesh_edit_kind_fill_attributes>) {
                const auto& [attributes, cached_texture_coordinates, color] = data.fill;
                const auto fills = [&attributes](rhino_mesh_attribute_flags attribute) { return magic_enum::enum_flags_test(attributes, attribute); };
                return all(values::flag_set_of(attributes), require(cached_texture_coordinates >= 0, values::Rhino_error::out_of_range)).and_then([&] {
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

extern "C" rhino_status rhino_mesh_edit_apply(const ON_Geometry* mesh, const rhino_mesh_edit* edit, ON_Geometry* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        borrowed(result),
        [mesh](const rhino_mesh_edit& request) { return piece_of<ON_Mesh>(mesh).and_then([&request](const ON_Mesh& source) { return perform_edit(source, request); }); },
        borrowed(edit));
}

// --- [JOINS]

extern "C" rhino_status rhino_meshes_join(
    const ON_Geometry* _Nonnull const* _Nullable meshes, size_t count, const rhino_color* _Nullable missing_colors, size_t color_count, ON_Geometry* _Nullable* _Nonnull result) noexcept {
    return values::boundary(borrowed(result), [=] {
        return build_from(
            [](const ON_SimpleArray<const ON_Mesh*>& sources, const ON_SimpleArray<ON_Color>& defaults) static {
                return require(defaults.Count() <= sources.Count(), values::Rhino_error::mismatched).and_then([&] {
                    return values::modify(std::make_unique<ON_Mesh>(),
                        [&](ON_Mesh& joined) { return RhinoJoinMeshesPreservingVertexAttributes(sources, joined, defaults.Count() == 0 ? nullptr : &defaults) && joined.IsValid(); });
                });
            },
            values::elements_of(meshes, count).and_then(pieces_of<ON_Mesh>),
            values::elements_of(missing_colors, color_count).and_then([](std::span<const rhino_color> colors) static { return values::simple_array_of(colors, values::color_of); }));
    });
}

// --- [BOOLEANS]

namespace {

auto combine(const ON_SimpleArray<const ON_Mesh*>& first,
    const ON_SimpleArray<const ON_Mesh*>& second,
    const rhino_mesh_boolean& request,
    const MxBooleanOptions& options,
    std::optional<ON_TextLog&> log,
    Boolean_output& output) -> std::expected<bool, values::Rhino_error> {
    ON_ProgressReporter reporter;
    reporter.SetSynchronousProgressCallbackFunction(
        [](ON__UINT_PTR share, double fraction) static noexcept {
            const std::atomic_ref done{*std::bit_cast<double*>(share)};
            const auto _ = iterate(done.load(std::memory_order::relaxed), [&](double held) {
                auto seen = held;
                return held >= fraction || done.compare_exchange_weak(seen, fraction, std::memory_order::relaxed) ? std::nullopt : std::optional{seen};
            });
        },
        std::bit_cast<ON__UINT_PTR>(request.share));
    return values::Cancellation{request.cancellation}.run([&](ON_Terminator* stop) {
        const auto run = [&](auto operation) {
            return operation(request.tolerance,
                request.overlap_tolerance,
                &output.changed,
                std::ref(output.meshes.items),
                nullptr,
                nullptr,
                log ? &*log : nullptr,
                stop,
                request.share == nullptr ? nullptr : &reporter,
                &output.sources,
                &options);
        };
        const auto resolve = [&](const ON_Mesh& alone) {
            return require(alone.IsClosed() && alone.IsValid(), values::Rhino_error::invalid).and_then([&] { return values::assign_range(output.sources.AppendNew(), std::array{0}); }).transform([&] {
                const auto resolved = borrowed(MX_MeshBooleanSelfUnion(alone, request.tolerance, stop, &output.changed));
                const bool accepted = resolved || !output.changed;
                output.changed = output.changed || resolved;
                std::ranges::for_each(resolved, [&output](ON_Mesh& mesh) { output.meshes.items.Append(&mesh); });
                return accepted;
            });
        };
        const auto pair = [&](auto operation) { return require(second.Count() > 0, values::Rhino_error::invalid).transform([&] { return run(operation); }); };
        return values::visit_enumerator(request.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_union>) {
                    return values::simple_array_of(std::views::concat(first, second)).and_then([&](const ON_SimpleArray<const ON_Mesh*>& all) {
                        return all.Count() == 1 ? resolve(*all[0]) : std::expected<bool, values::Rhino_error>{run([&all](auto... arguments) { return MX_MeshMeshBooleanUnion(all, arguments...); })};
                    });
                },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_intersection>) { return pair([&](auto... arguments) { return MX_MeshMeshBooleanIntersection(first, second, arguments...); }); },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_difference>) { return pair([&](auto... arguments) { return MX_MeshMeshBooleanDifference(first, second, arguments...); }); },
                [&](magic_enum::enum_constant<rhino_mesh_boolean_kind_split>) { return pair([&](auto... arguments) { return MX_MeshMeshBooleanSplit(first, second, arguments...); }); }
            });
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

auto meshes_of(Boolean_output& output, bool accepted) -> values::Geometry_rows<rhino_mesh_boolean_result, ON_Mesh> {
    auto meshes = accepted ? output.meshes.take() : std::vector<std::unique_ptr<ON_Mesh>>{};
    auto rows = std::views::indices(static_cast<int>(meshes.size())) | std::views::transform([&output](int index) {
        const auto sources = borrowed(output.sources.At(index));
        return rhino_mesh_boolean_result{.sources = sources ? sources->Array() : nullptr, .source_count = sources ? sources->UnsignedCount() : 0U, .open = false, .reserved = {}};
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(output.open,
        [&rows](int index) { std::ranges::for_each(data::outcomes::at(std::span{rows}, static_cast<std::size_t>(index)), [](rhino_mesh_boolean_result& row) static { row.open = true; }); });
    return {.rows = std::move(rows), .geometry = std::move(meshes)};
}

auto create_boolean(const rhino_mesh_boolean& request,
    const ON_SimpleArray<const ON_Mesh*>& first,
    const ON_SimpleArray<const ON_Mesh*>& second,
    const rhino_rows& meshes,
    const rhino_rows& facts,
    const rhino_rows& log) -> std::expected<rhino_mesh_boolean_outcome, values::Rhino_error> {
    Boolean_output output;
    const bool reports = facts.receive != nullptr;
    const MxBooleanOptions options{
        .m_open_cut_ends = reports ? &output.open_cut_ends : nullptr,
        .m_unmerged_output_pairs = reports ? &output.unmerged_pairs : nullptr,
        .m_open_outputs_of_closed_inputs = &output.open,
        .m_failed_input_pairs = reports ? &output.failed_pairs : nullptr,
        .m_complete_open_cuts = request.completes_open_cuts,
        .m_resolve_self_intersections = request.resolves_self_intersections
    };
    auto notes = log.receive != nullptr ? std::optional<ON_TextLog>{std::in_place, output.log} : std::nullopt;
    const auto publish = [&](bool accepted) {
        const auto outcome = !accepted ? rhino_mesh_boolean_outcome_declined : output.changed ? rhino_mesh_boolean_outcome_changed : rhino_mesh_boolean_outcome_unchanged;
        return require(outcome != rhino_mesh_boolean_outcome_changed || output.sources.Count() == output.meshes.items.Count(), values::Rhino_error::failed)
            .and_then([&] { return values::answer_texts(log, borrowed(&output.log)); })
            .and_then([&] { return values::answer(facts, facts_of(output, accepted)); })
            .and_then([&] { return values::answer(meshes, meshes_of(output, accepted)); })
            .transform([outcome] { return outcome; });
    };
    return all(values::positive(request.tolerance), require(ON_IsValid(request.overlap_tolerance) && request.overlap_tolerance >= 0.0, values::Rhino_error::out_of_range))
        .and_then([&] { return combine(first, second, request, options, notes ? std::optional<ON_TextLog&>{*notes} : std::nullopt, output); })
        .and_then(publish);
}

}

extern "C" rhino_status rhino_mesh_boolean_create(const rhino_mesh_boolean* boolean, rhino_mesh_boolean_outcome* outcome, rhino_rows meshes, rhino_rows facts, rhino_rows log) noexcept {
    return values::boundary(
        borrowed(outcome),
        [&](const rhino_mesh_boolean& request, const rhino_rows& receiver) {
            return build_from([&](const ON_SimpleArray<const ON_Mesh*>& first, const ON_SimpleArray<const ON_Mesh*>& second) { return create_boolean(request, first, second, receiver, facts, log); },
                values::elements_of(request.first, request.first_count).and_then(pieces_of<ON_Mesh>),
                values::elements_of(request.second, request.second_count).and_then(pieces_of<ON_Mesh>));
        },
        borrowed(boolean),
        values::receiver_of(meshes));
}

// --- [FIELDS]

namespace {

auto laplacian_of(const ON_Mesh& mesh, std::span<const double> field) -> std::expected<ON_SimpleArray<double>, values::Rhino_error> {
    const auto count = mesh.Topology().TopVertexCount();
    return require(std::cmp_equal(field.size(), count) && std::ranges::all_of(field, [](double value) static { return ON_IsValid(value); }), values::Rhino_error::mismatched)
        .and_then([field] { return values::simple_array_of(field); })
        .and_then([&](ON_SimpleArray<double> samples) {
            return require(RhinoApplyTopologyLaplacianToScalar(mesh, samples), values::Rhino_error::declined)
                .and_then([&] { return require(samples.Count() == count, values::Rhino_error::mismatched); })
                .transform([&samples] {
                    std::ranges::replace_if(samples, [](double sample) static { return !ON_IsValid(sample); }, std::numeric_limits<double>::quiet_NaN());
                    return std::move(samples);
                });
        });
}

}

extern "C" rhino_status rhino_mesh_laplacian_read(const ON_Geometry* mesh, const double* _Nullable input, size_t count, rhino_rows samples) noexcept {
    return values::boundary(samples, [=] { return build_from(laplacian_of, piece_of<ON_Mesh>(mesh), values::elements_of(input, count)); });
}

// --- [PROXIMITY]

namespace {

auto locate(const ON_Mesh& mesh, rhino_mesh_location& location) -> std::expected<ON_3dPoint, values::Rhino_error> {
    return present(mesh.m_F.At(location.face), values::Rhino_error::failed).and_then([&](const ON_MeshFace& facet) {
        const auto& [first, second, third, fourth] = facet.vi;
        const auto point = ON_3dSimplex{mesh.Vertex(first), mesh.Vertex(second), mesh.Vertex(third), mesh.Vertex(fourth)}.Evaluate(std::data(location.weights));
        return require(point.IsValid(), values::Rhino_error::failed).transform([&] {
            location.point = std::bit_cast<rhino_point>(point);
            return point;
        });
    });
}

auto closest(const ON_Mesh& first, const ON_Mesh& second, double limit, bool threaded) -> std::expected<rhino_mesh_proximity, values::Rhino_error> {
    rhino_mesh_proximity found{};
    const bool unbounded = std::bit_cast<std::uint64_t>(limit) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE);
    return require((unbounded || (ON_IsValid(limit) && limit >= 0.0)) && first.IsNotEmpty() && second.IsNotEmpty() && first.IsValid() && second.IsValid(), values::Rhino_error::invalid)
        .and_then([&] {
            const auto first_box = first.BoundingBox();
            const auto second_box = second.BoundingBox();
            const auto widest = std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0);
            const auto radius = std::nextafter(std::min(unbounded ? first_box.MaximumDistanceTo(second_box) : limit, widest), widest);
            return require((unbounded || !first_box.IsFartherThan(radius, second_box))
                               && ON_GetMeshMeshClosestPoint(first, second, radius, threaded, &found.a.face, std::data(found.a.weights), &found.b.face, std::data(found.b.weights)),
                values::Rhino_error::declined);
        })
        .and_then([&] {
            return build_from(
                [&](const ON_3dPoint& on_first, const ON_3dPoint& on_second) {
                    return require(unbounded || on_first.DistanceTo(on_second) <= limit, values::Rhino_error::declined).transform([&found] { return found; });
                },
                locate(first, found.a),
                locate(second, found.b));
        });
}

auto build_tree(const ON_Geometry& geometry, rhino_cancellation cancellation) -> std::expected<void, values::Rhino_error> {
    return values::Cancellation{cancellation}.run([&geometry](ON_Terminator* stop) {
        return values::as<ON_Mesh>(geometry)
            .transform([stop](const ON_Mesh& mesh) { return mesh.MeshTree(true, stop) != nullptr; })
            .or_else([&](values::Rhino_error) { return values::as<ON_Curve>(geometry).transform([](const ON_Curve& curve) static { return curve.SharedCurveTree() != nullptr; }); })
            .or_else([&](values::Rhino_error) { return values::as<ON_Surface>(geometry).transform([](const ON_Surface& surface) static { return surface.SharedSurfaceTree() != nullptr; }); })
            .and_then([](bool built) static { return require(built, values::Rhino_error::declined); });
    });
}

}

extern "C" rhino_status rhino_meshes_closest_points_read(const ON_Geometry* first, const ON_Geometry* second, double limit, bool threaded, rhino_mesh_proximity* pair) noexcept {
    return values::boundary(borrowed(pair),
        [=] { return build_from([&](const ON_Mesh& mesh_a, const ON_Mesh& mesh_b) { return closest(mesh_a, mesh_b, limit, threaded); }, piece_of<ON_Mesh>(first), piece_of<ON_Mesh>(second)); });
}

extern "C" rhino_status rhino_search_tree_build(const ON_Geometry* geometry, rhino_cancellation cancellation) noexcept {
    return values::boundary([=] { return piece_of<ON_Geometry>(geometry).and_then([cancellation](const ON_Geometry& lent) { return build_tree(lent, cancellation); }); });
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
        return require(has_components(source.get(), edges, vertices), values::Rhino_error::out_of_range).and_then([&] {
            return build_from(build, values::simple_array_of(edges), values::simple_array_of(vertices));
        });
    };
    return require(minimum_edge_length >= 0.0 && (!edges.empty() || !vertices.empty()) && std::in_range<int>(edges.size()) && std::in_range<int>(vertices.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            const auto mesh = values::as<ON_Mesh>(geometry);
            return mesh ? mesh.and_then(create) : values::as<ON_SubD>(geometry).and_then(create);
        });
}

}

extern "C" rhino_status rhino_edge_slider_create(const ON_Geometry* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rhino_edge_slider* _Nullable* _Nonnull slider) noexcept {
    return values::boundary(borrowed(slider), values::main_thread_only([=] {
        return build_from(create_slider, piece_of<ON_Geometry>(geometry), values::elements_of(edges, edge_count), values::elements_of(vertices, vertex_count), values::valid(minimum_edge_length));
    }));
}

extern "C" void rhino_edge_slider_destroy(rhino_edge_slider* _Nullable slider) noexcept { values::Release_on_main_thread<rhino_edge_slider>{}(slider); }

extern "C" rhino_status rhino_edge_slider_slide(rhino_edge_slider* slider, rhino_edge_slide slide, const rhino_point* _Nullable toward, rhino_edge_slide_result* result) noexcept {
    return values::boundary(borrowed(result),
        values::main_thread_only([slide, toward](rhino_edge_slider& held) {
            return decode_optional(borrowed(toward), values::point_of).and_then([&](std::optional<ON_3dPoint> at) { return held.visit([&](auto& active) { return active.slide(slide, at); }); });
        }),
        borrowed(slider));
}

}
