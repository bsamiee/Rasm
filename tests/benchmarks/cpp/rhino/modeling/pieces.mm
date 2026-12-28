#include "pieces.hpp"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <thread>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/modeling/meshes.h"
#include "rhino/modeling/subds.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.hpp"

namespace bench::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::size_t piece_count = 64U;
constexpr unsigned faces_per_side = 16U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto corners_of(const ON_BoundingBox& box) -> std::array<ON_3dPoint, 8> {
    return {box.Corner(0, 0, 0), box.Corner(1, 0, 0), box.Corner(1, 1, 0), box.Corner(0, 1, 0), box.Corner(0, 0, 1), box.Corner(1, 0, 1), box.Corner(1, 1, 1), box.Corner(0, 1, 1)};
}

auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<const ON_Mesh> {
    auto corners = corners_of(box);
    return std::unique_ptr<const ON_Mesh>{RhinoMeshBox(corners.data(), 1, 1, 1)};
}

auto across_pieces(benchmark::State& state, const std::invocable<std::size_t> auto& work) -> rhino_status {
    const auto workers = static_cast<std::size_t>(state.range(0));
    std::vector statuses(workers, rhino_status_done);
    const auto run = [&](std::size_t worker) {
        statuses[worker] = std::ranges::max(std::views::iota(worker, piece_count) | std::views::stride(workers) | std::views::transform(std::cref(work)) | std::ranges::to<std::vector>());
    };
    const auto spread = [&] {
        const auto others = std::views::iota(1UZ, workers) | std::views::transform([&run](std::size_t worker) { return std::jthread{std::cref(run), worker}; }) | std::ranges::to<std::vector>();
        run(0UZ);
    };
    return measure(state, [&] {
        spread();
        return std::ranges::max(statuses);
    });
}

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto mesh_difference(benchmark::State& state) -> void {
    const ON_3dVector brick{215.0, 102.5, 65.0};
    const auto origins = std::views::indices(piece_count)
                         | std::views::transform([](std::size_t index) static { return ON_3dPoint{225.0 * static_cast<double>(index % 8U), 0.0, 75.0 * static_cast<double>(index / 8U)}; });
    const auto bricks = origins | std::views::transform([&brick](const ON_3dPoint& origin) { return box_mesh(ON_BoundingBox{origin, origin + brick}); }) | std::ranges::to<std::vector>();
    const auto openings =
        origins | std::views::transform([&brick](const ON_3dPoint& origin) { return box_mesh(ON_BoundingBox{origin + 0.5 * brick, origin + 1.5 * brick}); }) | std::ranges::to<std::vector>();
    std::vector<std::unique_ptr<ON_Geometry>> cuts(piece_count);
    const auto cut = [&](std::size_t index) {
        const void* const solid = bricks[index].get();
        const void* const opening = openings[index].get();
        const rhino_mesh_boolean request{
            .first = &solid,
            .first_count = 1U,
            .second = &opening,
            .second_count = 1U,
            .tolerance = 1.0e-6,
            .overlap_tolerance = 1.0e-6,
            .kind = rhino_mesh_boolean_kind_difference,
            .completes_open_cuts = false,
            .resolves_self_intersections = false,
            .reserved = {},
            .cancellation = {},
            .progress = {}
        };
        const rhino_owned_rows receiver{.context = &cuts[index], .receive = [](void* context, const void*, std::size_t count, const void* batch, rhino_take_row take) static {
                                            static_cast<std::unique_ptr<ON_Geometry>*>(context)->reset(count == 1U ? static_cast<ON_Geometry*>(take(batch, 0U)) : nullptr);
                                            return count == 1U ? rhino_status_done : rhino_status_failed;
                                        }};
        rhino_mesh_boolean_outcome outcome{};
        return rhino_mesh_boolean_create(&request, &outcome, receiver, {}, {});
    };
    verify_oracle(state, rhino_status_done, across_pieces(state, cut));
    const auto remaining = 7.0 / 8.0 * brick.x * brick.y * brick.z;
    const auto whole = std::ranges::count_if(cuts, [remaining](const std::unique_ptr<ON_Geometry>& piece) {
        const auto* const mesh = ON_Mesh::Cast(piece.get());
        ON_MassProperties volume;
        return mesh != nullptr && mesh->VolumeMassProperties(volume) && std::abs(std::abs(volume.m_mass) - remaining) <= 1.0e-6 * remaining;
    });
    verify_oracle(state, static_cast<std::ptrdiff_t>(piece_count), whole);
    processed(state, piece_count, 0);
}

[[gnu::aligned(128)]] auto subd_copies(benchmark::State& state) -> void {
    const auto corners = corners_of(ON_BoundingBox{ON_3dPoint::Origin, ON_3dPoint{1.0, 1.0, 1.0}});
    ON_SubD shared;
    const bool made = ON_SubD::CreateSubDBox(corners.data(), ON_SubDEdgeTag::Crease, faces_per_side, faces_per_side, faces_per_side, &shared) != nullptr;
    const rhino_subd_edit edit{
        .kind = rhino_subd_edit_kind_symmetry,
        .reserved = 0U,
        .parameters =
            {.symmetry =
                    {.mirror = rhino::values::plane_record(ON_Plane{ON_3dPoint{0.5, 0.5, 0.5}, ON_3dVector::XAxis}),
                        .axis = {},
                        .kind = rhino_subd_symmetry_kind_reflect,
                        .rotations = 0U,
                        .world = false,
                        .reserved = {}}},
        .components = nullptr,
        .count = 0U
    };
    std::vector<std::unique_ptr<ON_Geometry>> copies(piece_count);
    const auto copy = [&](std::size_t index) {
        std::int32_t refused{};
        return rhino_subd_edit_apply(&shared, &edit, nullptr, {}, std::out_ptr(copies[index]), &refused);
    };
    const auto run = [&] {
        verify_oracle(state, rhino_status_done, across_pieces(state, copy));
        const auto symmetric = std::ranges::count_if(copies, [](const std::unique_ptr<ON_Geometry>& piece) static {
            const auto* const subd = ON_SubD::Cast(piece.get());
            return subd != nullptr && subd->Symmetry().IsSet();
        });
        verify_oracle(state, static_cast<std::ptrdiff_t>(piece_count), symmetric);
        processed(state, piece_count, 0);
    };
    made ? run() : state.SkipWithError("openNURBS refused the SubD box");
}

}
