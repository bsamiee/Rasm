#include "rhino/modeling/meshes/joins.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <opennurbs_plus_meshbooleans_impl.h>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr values::Overloaded fact_of{
    [](rasm_rhino_mesh_boolean_fact_kind kind) static { return rasm_rhino_mesh_boolean_fact{.point = {}, .first = 0, .second = 0, .kind = kind, .reserved = 0U}; },
    [](rasm_rhino_mesh_boolean_fact_kind kind, const ON_3dPoint& end) static {
        return rasm_rhino_mesh_boolean_fact{.point = std::bit_cast<rasm_rhino_point>(end), .first = 0, .second = 0, .kind = kind, .reserved = 0U};
    },
    [](rasm_rhino_mesh_boolean_fact_kind kind, ON_2dex pair) static { return rasm_rhino_mesh_boolean_fact{.point = {}, .first = pair.i, .second = pair.j, .kind = kind, .reserved = 0U}; },
    [](rasm_rhino_mesh_boolean_fact_kind kind, int output) static { return rasm_rhino_mesh_boolean_fact{.point = {}, .first = output, .second = 0, .kind = kind, .reserved = 0U}; }
};

auto combine(const ON_SimpleArray<const ON_Mesh*>& first, std::optional<const ON_SimpleArray<const ON_Mesh*>&> second, const rasm_rhino_mesh_boolean& request, ON_SimpleArray<ON_Mesh*>& meshes)
    -> std::expected<std::vector<rasm_rhino_mesh_boolean_fact>, values::Rhino_error> {
    ON_3dPointArray open_cut_ends;
    ON_SimpleArray<ON_2dex> unmerged_pairs;
    ON_SimpleArray<int> open_outputs;
    ON_SimpleArray<ON_2dex> failed_pairs;
    ON_SimpleArray<ON_Mesh*> made;
    bool changed{};
    values::Cancellation asked{request.cancellation};
    ON_Terminator* const terminator = asked.terminator().transform([](ON_Terminator& held) static { return &held; }).value_or(nullptr);
    const MxBooleanOptions options{
        .m_open_cut_ends = &open_cut_ends,
        .m_unmerged_output_pairs = &unmerged_pairs,
        .m_open_outputs_of_closed_inputs = &open_outputs,
        .m_failed_input_pairs = &failed_pairs,
        .m_complete_open_cuts = request.completes_open_cuts,
        .m_resolve_self_intersections = request.resolves_self_intersections
    };
    const auto discard = boost::scope::scope_exit{[&made] { std::ranges::for_each(made, [](ON_Mesh* mesh) static { const std::unique_ptr<ON_Mesh> released{mesh}; }); }};
    return values::build_from(
        [&](double tolerance, double overlap) {
            const auto ran = [&](auto run, const auto&... sets) {
                return values::require(run(sets..., tolerance, overlap, &changed, made, nullptr, nullptr, nullptr, terminator, nullptr, nullptr, &options), values::Rhino_error::declined);
            };
            const auto paired = [&](auto run) {
                return second.transform([&](const ON_SimpleArray<const ON_Mesh*>& other) { return ran(run, first, other); }).value_or(std::unexpected{values::Rhino_error::invalid});
            };
            return values::visit_enumerator(request.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_mesh_boolean_kind_union>) {
                        ON_SimpleArray<const ON_Mesh*> inputs{first};
                        std::ranges::for_each(second, [&inputs](const ON_SimpleArray<const ON_Mesh*>& more) { inputs.Append(more.Count(), more.Array()); });
                        return ran([](auto&&... arguments) static { return MX_MeshMeshBooleanUnion(std::forward<decltype(arguments)>(arguments)...); }, inputs);
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_mesh_boolean_kind_intersection>) {
                        return paired([](auto&&... arguments) static { return MX_MeshMeshBooleanIntersection(std::forward<decltype(arguments)>(arguments)...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_mesh_boolean_kind_difference>) {
                        return paired([](auto&&... arguments) static { return MX_MeshMeshBooleanDifference(std::forward<decltype(arguments)>(arguments)...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_mesh_boolean_kind_split>) {
                        return paired([](auto&&... arguments) static { return MX_MeshMeshBooleanSplit(std::forward<decltype(arguments)>(arguments)...); });
                    }
                })
                .and_then([&] { return values::require(!ON_Terminator::TerminationRequested(terminator), values::Rhino_error::declined); })
                .transform([&] {
                    const auto facts_of = [](rasm_rhino_mesh_boolean_fact_kind kind, const auto& found) static {
                        return found | std::views::transform(std::bind_front(fact_of, kind)) | std::ranges::to<std::vector>();
                    };
                    auto facts =
                        std::array{
                            facts_of(rasm_rhino_mesh_boolean_fact_kind_open_cut_end, open_cut_ends),
                            facts_of(rasm_rhino_mesh_boolean_fact_kind_unmerged_pair, unmerged_pairs),
                            facts_of(rasm_rhino_mesh_boolean_fact_kind_open_result, open_outputs),
                            facts_of(rasm_rhino_mesh_boolean_fact_kind_failed_pair, failed_pairs),
                            std::vector<rasm_rhino_mesh_boolean_fact>(changed ? 0U : 1U, fact_of(rasm_rhino_mesh_boolean_fact_kind_unchanged))
                        }
                        | std::views::join
                        | std::ranges::to<std::vector>();
                    meshes = std::move(made);
                    return facts;
                });
        },
        values::positive(request.tolerance),
        values::valid(request.overlap_tolerance).and_then([](double overlap) static {
            return values::require(overlap >= 0.0, values::Rhino_error::out_of_range).transform([overlap] { return overlap; });
        }));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_mesh_join_create(const void* meshes, const rasm_rhino_color* _Nullable missing_colors, size_t count, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [=](const ON_SimpleArray<const ON_Mesh*>& sources) {
            return values::elements_of(missing_colors, count)
                .and_then([&](std::span<const rasm_rhino_color> colors) {
                    return values::require(colors.size() <= sources.UnsignedCount(), values::Rhino_error::mismatched).and_then([&] { return values::simple_array_of(colors, values::color_of); });
                })
                .and_then([&](const ON_SimpleArray<ON_Color>& defaults) {
                    return values::modify(std::make_unique<ON_Mesh>(),
                        [&](ON_Mesh& joined) { return RhinoJoinMeshesPreservingVertexAttributes(sources, joined, defaults.Count() == 0 ? nullptr : &defaults) && joined.IsValid(); });
                });
        },
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(meshes)));
}

extern "C" rasm_rhino_status rasm_rhino_mesh_boolean_create(const void* first, const void* _Nullable second, const rasm_rhino_mesh_boolean* boolean, void* meshes, rasm_rhino_rows facts) noexcept {
    return values::boundary(
        [=](const ON_SimpleArray<const ON_Mesh*>& inputs, const rasm_rhino_mesh_boolean& request, ON_SimpleArray<ON_Mesh*>& results) {
            return combine(inputs, values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(second)), request, results)
                .transform([&](const std::vector<rasm_rhino_mesh_boolean_fact>& found) { values::deliver(facts, found); });
        },
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Mesh*>*>(first)),
        values::borrowed(boolean),
        values::borrowed(static_cast<ON_SimpleArray<ON_Mesh*>*>(meshes)));
}

}
