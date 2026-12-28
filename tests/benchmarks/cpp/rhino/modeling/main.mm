#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <random>
#include <ranges>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/modeling/cages.h"
#include "rhino/modeling/meshes.h"
#include "rhino/modeling/morphs.h"
#include "rhino/modeling/subds.h"
#include "rhino_host/runtime.hpp"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t deformation_seed = 0x517CC1B7U;
constexpr double half_extent = 10.0;
constexpr int cage_order = 4;
constexpr std::size_t piece_count = 64U;
constexpr unsigned faces_per_side = 16U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Caged_morph {
    ON_NurbsCage cage;
    ON_Xform world_to_parameter;
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;

    auto places(const ON_3dPoint& source, const ON_3dPoint& moved) const -> bool { return cage.PointAt(world_to_parameter * source).DistanceTo(moved) <= ON_SQRT_EPSILON * half_extent; }
};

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

// --- [FIXTURES] ------------------------------------------------------------------------

auto caged_morph(std::mt19937& engine) -> std::expected<Caged_morph, std::string> {
    ON_MorphControl control;
    auto& cage = control.m_nurbs_cage;
    control.m_varient = static_cast<int>(rhino_control_kind_cage);
    cage = ON_NurbsCage{
        ON_BoundingBox{ON_3dPoint{-half_extent, -half_extent, -half_extent}, ON_3dPoint{half_extent, half_extent, half_extent}}, cage_order, cage_order, cage_order, cage_order, cage_order, cage_order
    };
    return rhino::values::require(ON_GetCageXform(cage, control.m_nurbs_cage0), rhino::values::Rhino_error::invalid)
        .and_then([&] {
            return data::outcomes::each(std::views::indices(cage.CVCount()), [&](int index) {
                const auto [r, s, t] = std::array{index % cage_order, index / cage_order % cage_order, index / cage_order / cage_order};
                ON_3dPoint point;
                const bool held = cage.GetCV(r, s, t, point);
                const auto jitter = [&engine] { return std::uniform_real_distribution<>{-1.0, 1.0}(engine); };
                return rhino::values::require(held && cage.SetCV(r, s, t, point + ON_3dVector{jitter(), jitter(), jitter()}), rhino::values::Rhino_error::invalid);
            });
        })
        .and_then([&] {
            const rhino_morph_definition definition{.kind = rhino_morph_kind_control, .reserved = 0U, .source = {.control = &control}};
            Caged_morph made{.cage = cage, .world_to_parameter = control.m_nurbs_cage0, .morph = nullptr};
            return rhino::values::outcome_of(rhino_morph_create(&definition, 1U, std::out_ptr(made.morph))).transform([&made] { return std::move(made); });
        })
        .transform_error([](rhino::values::Rhino_error) static { return std::string{"Rhino refused the cage fixture"}; });
}

auto sampled_point(std::mt19937& engine) -> ON_3dPoint {
    const auto along = [&engine](double reach) { return std::uniform_real_distribution<>{-reach, reach}(engine); };
    return ON_3dPoint{along(half_extent), along(0.25 * half_extent), along(0.25 * half_extent)};
}

auto measured(benchmark::State& state, std::invocable auto apply, std::invocable auto refill) -> std::expected<void, std::string> {
    const auto status = measure(state, apply, refill);
    verify(state, rhino_status_done, status);
    return state.skipped() ? std::unexpected{std::string{"Rhino refused the measured morph"}} : std::expected<void, std::string>{};
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto morph_points(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    std::mt19937 engine{deformation_seed ^ static_cast<std::uint32_t>(count)};
    const auto matched = caged_morph(engine).and_then([&](const Caged_morph& caged) {
        std::vector<rhino_point> points(count);
        std::ranges::generate(points, [&engine] { return std::bit_cast<rhino_point>(sampled_point(engine)); });
        auto moved = points;
        return measured(
            state, [&] { return rhino_morph_points_apply(caged.morph.get(), moved.data(), moved.size()); }, [&] { std::ranges::copy(points, moved.begin()); })
            .transform([&] {
                return std::ranges::count_if(std::views::zip(points, moved), [&caged](const auto& pair) {
                    const auto& [source, placed] = pair;
                    return caged.places(std::bit_cast<ON_3dPoint>(source), std::bit_cast<ON_3dPoint>(placed));
                });
            });
    });
    verify(state, static_cast<std::ptrdiff_t>(count), matched);
    processed(state, state.range(0), 2U * count * sizeof(rhino_point));
}

[[gnu::aligned(128)]] auto morph_mesh(benchmark::State& state) -> void {
    const auto side = static_cast<int>(state.range(0));
    const int count = side * side;
    std::mt19937 engine{deformation_seed ^ static_cast<std::uint32_t>(count)};
    const auto matched = caged_morph(engine).and_then([&](const Caged_morph& caged) {
        ON_Mesh flat{(side - 1) * (side - 1), count, true, true};
        std::ranges::for_each(std::views::indices(count), [&](int index) { flat.SetVertex(index, sampled_point(engine)); });
        std::ranges::for_each(std::views::indices((side - 1) * (side - 1)), [&](int face) {
            const int first = face / (side - 1) * side + face % (side - 1);
            flat.SetQuad(face, first, first + 1, first + side + 1, first + side);
        });
        flat.ComputeVertexNormals();
        ON_Mesh moved{flat};
        constexpr rhino_morph_settings settings{.tolerance = 0.001, .preserve_structure = false, .quick_preview = false, .reserved = {}};
        return measured(
            state, [&] { return rhino_morph_geometry_apply(caged.morph.get(), settings, &moved); }, [&] { moved = flat; })
            .transform([&] { return std::ranges::count_if(std::views::indices(count), [&](int index) { return caged.places(flat.Vertex(index), moved.Vertex(index)); }); });
    });
    verify(state, static_cast<std::ptrdiff_t>(count), matched);
    processed(state, count, static_cast<std::size_t>(count) * (sizeof(ON_3dPoint) + sizeof(ON_3fPoint) + sizeof(ON_3fVector)));
}

[[gnu::aligned(128)]] auto mesh_difference(benchmark::State& state) -> void {
    const ON_3dVector brick{215.0, 102.5, 65.0};
    const auto origins = std::views::indices(piece_count) | std::views::transform([](std::size_t index) static {
        const auto course = index / 8U;
        return ON_3dPoint{225.0 * static_cast<double>(index % 8U), 0.0, 75.0 * static_cast<double>(course)};
    });
    const auto bricks = origins | std::views::transform([&brick](const ON_3dPoint& origin) { return box_mesh(ON_BoundingBox{origin, origin + brick}); }) | std::ranges::to<std::vector>();
    const auto openings =
        origins | std::views::transform([&brick](const ON_3dPoint& origin) { return box_mesh(ON_BoundingBox{origin + 0.5 * brick, origin + 1.5 * brick}); }) | std::ranges::to<std::vector>();
    std::vector<std::unique_ptr<ON_Geometry>> cuts(piece_count);
    const auto cut = [&](std::size_t index) {
        const ON_Geometry* const solid = bricks[index].get();
        const ON_Geometry* const opening = openings[index].get();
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
        const rhino_rows receiver{.context = &cuts[index], .receive = [](void* context, const void*, std::size_t count, ON_Geometry** geometry) static {
                                      static_cast<std::unique_ptr<ON_Geometry>*>(context)->reset(count == 1U ? std::exchange(*geometry, nullptr) : nullptr);
                                      return count == 1U ? rhino_status_done : rhino_status_failed;
                                  }};
        rhino_mesh_boolean_outcome outcome{};
        return rhino_mesh_boolean_create(&request, &outcome, receiver, {}, {});
    };
    verify(state, rhino_status_done, across_pieces(state, cut));
    const auto remaining = 7.0 / 8.0 * brick.x * brick.y * brick.z;
    const auto whole = std::ranges::count_if(cuts, [remaining](const std::unique_ptr<ON_Geometry>& piece) {
        const auto* const mesh = ON_Mesh::Cast(piece.get());
        ON_MassProperties volume;
        return mesh != nullptr && mesh->VolumeMassProperties(volume) && std::abs(std::abs(volume.m_mass) - remaining) <= 1.0e-6 * remaining;
    });
    verify(state, static_cast<std::ptrdiff_t>(piece_count), whole);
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
    std::mutex copying;
    std::vector<std::unique_ptr<ON_SubD>> copies(piece_count);
    const auto copy = [&](std::size_t index) {
        copies[index] = std::invoke([&] {
            const std::scoped_lock held{copying};
            return std::make_unique<ON_SubD>(shared);
        });
        std::int32_t refused{};
        return rhino_subd_edit_apply(copies[index].get(), &edit, nullptr, {}, &refused);
    };
    const auto run = [&] {
        verify(state, rhino_status_done, across_pieces(state, copy));
        const auto symmetric = std::ranges::count_if(copies, [](const std::unique_ptr<ON_SubD>& subd) static { return subd->Symmetry().IsSet(); });
        verify(state, static_cast<std::ptrdiff_t>(piece_count), symmetric);
        processed(state, piece_count, 0);
    };
    made ? run() : state.SkipWithError("openNURBS refused the SubD box");
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    constexpr auto run = [](benchmark::State& state, auto operation, auto... arguments) static {
        @autoreleasepool {
            with_geometry_kernel(state, [&] { operation(state, arguments...); });
        }
    };
    benchmark::RegisterBenchmark("modeling/morph_points", run, morph_points)->ArgName("points")->RangeMultiplier(8)->Range(512, 262'144)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("modeling/morph_mesh", run, morph_mesh)->ArgName("side")->RangeMultiplier(4)->Range(16, 256)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("modeling/mesh_difference", run, mesh_difference)->ArgName("workers")->Arg(1)->Arg(4)->UseRealTime();
    benchmark::RegisterBenchmark("modeling/subd_copies", run, subd_copies)->ArgName("workers")->Arg(1)->Arg(4)->UseRealTime();
}
