#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "geometry/meshes/atlas.h"
#include "geometry/meshes/curvature.h"
#include "geometry/meshes/drainage.h"
#include "geometry/meshes/openness.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hxx"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> triangles{131'072, 2'097'152};
constexpr std::int64_t part_triangles = 512;
constexpr std::array<std::int64_t, 2> sites{65'536, 1'048'576};
constexpr auto extent = 4.0F;
constexpr auto shelter = 2.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    float rise;
    float wave;

    static auto phase(float x) -> float { return 2.0F * std::numbers::pi_v<float> * x / extent; }

    auto slope(float x) const -> float { return -wave * phase(1.0F) * std::sin(phase(x)); }

    auto height(float x, float y) const -> float { return rise * y + wave * std::cos(phase(x)); }

    auto curvature(float x) const -> float {
        const float bend = wave * phase(1.0F) * phase(1.0F) * std::cos(phase(x));
        const float tilt = 1.0F + rise * rise;
        return bend * tilt / std::pow(tilt + slope(x) * slope(x), 1.5F);
    }

    auto solid(std::uint32_t cells) const -> test::meshes::Solid {
        auto made = test::meshes::sheet(cells, cells, [&](float u, float v) { return packed_float3{.x = extent * u, .y = extent * v, .z = height(extent * u, extent * v)}; });
        made.normals =
            made.triangles | std::views::transform([&](std::uint32_t vertex) { return packed_float3{.x = -slope(made.positions[vertex].x), .y = -rise, .z = 1.0F}; }) | std::ranges::to<std::vector>();
        return made;
    }
};

struct Bake {
    test::meshes::Stage stage;
    test::meshes::Chart_sheet charts;
    std::uint32_t side;

    auto whole() const -> mesh_window { return {.x = 0U, .y = 0U, .width = side, .height = side}; }

    auto column(std::size_t index) const -> float { return extent * (static_cast<float>(index % side) + 0.5F) / static_cast<float>(side); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cells_of(const benchmark::State& state) -> std::uint32_t { return static_cast<std::uint32_t>(std::lround(std::sqrt(0.5 * static_cast<double>(state.range(0))))); }

auto baked(std::span<const test::meshes::Solid> solids, std::int64_t count) -> std::expected<Bake, mesh_status> {
    const auto side = static_cast<std::uint32_t>(std::lround(std::sqrt(static_cast<double>(count))));
    return test::meshes::staged(solids).and_then([&](test::meshes::Stage stage) {
        return test::meshes::charted(*stage.shapes.front(), side, side).transform([&](test::meshes::Chart_sheet charts) {
            return Bake{.stage = std::move(stage), .charts = std::move(charts), .side = side};
        });
    });
}

auto mean(std::ranges::input_range auto&& values) -> double {
    const auto [sum, count] = std::ranges::fold_left(values, std::array{0.0, 0.0}, [](const std::array<double, 2>& held, double value) static { return std::array{held[0] + value, held[1] + 1.0}; });
    return sum / count;
}

auto over_texels(benchmark::State& state, const std::expected<Bake, mesh_status>& bake, const std::invocable<const Bake&> auto& work, double tolerance, const std::invocable<const Bake&> auto& error)
    -> void {
    const auto timed = [&](const Bake& held) {
        verify(state, mesh_status_done, std::invoke(work, held));
        const auto status = measure(state, [&] { return std::invoke(work, held); });
        verify(state, mesh_status_done, status);
        verify(state, 0.0, std::invoke(error, held), tolerance);
    };
    bake ? timed(*bake) : verify(state, mesh_status_done, bake.error());
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto shape_case(benchmark::State& state) -> void {
    const auto cells = cells_of(state);
    const auto solid = Ground{.rise = 0.25F, .wave = 0.1F}.solid(cells);
    const auto body = solid.body();
    const auto made = measure(state, [&] {
        mesh_shape* shape{};
        const auto status = mesh_shapes_create(&body, 1UZ, nullptr, nullptr, nullptr, &shape);
        const mesh_edge* edges{};
        const std::uint32_t* sides{};
        std::size_t count{};
        return status == mesh_status_done && mesh_shape_edges_read(std::unique_ptr<mesh_shape, test::meshes::Release>{shape}.get(), nullptr, nullptr, &edges, &count, &sides) == mesh_status_done
                   ? count
                   : 0UZ;
    });
    verify(state, std::size_t{cells} * (3UZ * cells + 2UZ), made);
}

auto sites_case(benchmark::State& state) -> void {
    const std::array solids{Ground{.rise = 0.25F, .wave = 0.1F}.solid(cells_of(state))};
    std::vector<mesh_site> found(static_cast<std::size_t>(state.range(1)));
    const auto read = [&](const Bake& bake) {
        const auto places = test::meshes::charted(*bake.charts.atlas, bake.whole());
        return mesh_sites_read(&places, mesh_space_scene, {}, nullptr, nullptr, found.data(), nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
    };
    over_texels(state, baked(solids, state.range(1)), read, 1.0e-3, [&](const Bake&) { return 1.0 - mean(found | std::views::transform(&mesh_site::coverage)); });
}

auto curvature_case(benchmark::State& state) -> void {
    constexpr Ground ground{.rise = 0.25F, .wave = 0.1F};
    constexpr std::array radii{0.01F, 0.04F, 0.16F, 0.64F};
    const std::array solids{ground.solid(cells_of(state))};
    std::vector<packed_float2> found(radii.size() * static_cast<std::size_t>(state.range(1)));
    const auto bend = [&](const Bake& bake) {
        const auto places = test::meshes::charted(*bake.charts.atlas, bake.whole());
        return mesh_curvature_measure(&places, radii.data(), radii.size(), 0.01F, mesh_space_raster, nullptr, nullptr, found.data(), nullptr);
    };
    const auto error = [&](const Bake& bake) {
        return mean(std::views::indices(found.size()) | std::views::transform([&](std::size_t index) { return std::abs(found[index].x + found[index].y - ground.curvature(bake.column(index))); }))
               / static_cast<double>(ground.curvature(0.0F));
    };
    over_texels(state, baked(solids, state.range(1)), bend, 0.1, error);
}

auto clusters_case(benchmark::State& state) -> void {
    constexpr Ground ground{.rise = 0.25F, .wave = 0.1F};
    constexpr auto radius = 0.04F;
    const std::array solids{ground.solid(cells_of(state))};
    const mesh_site site{.body = 0U, .triangle = 0U, .weights = {0.3F, 0.3F}, .coverage = 1.0F};
    packed_float2 found{};
    std::expected<test::meshes::Stage, mesh_status> stage{std::unexpected{mesh_status_failed}};
    const auto status = measure(
        state,
        [&] {
            return stage
                .transform([&](const test::meshes::Stage& held) {
                    const auto places = test::meshes::listed(*held.scene, std::span{&site, 1UZ});
                    return mesh_curvature_measure(&places, &radius, 1UZ, 0.01F, mesh_space_scene, nullptr, nullptr, &found, nullptr);
                })
                .value_or(mesh_status_failed);
        },
        [&] { stage = test::meshes::staged(solids); });
    verify(state, mesh_status_done, status);
    verify(state, 1.0, static_cast<double>((found.x + found.y) / ground.curvature(0.0F)), 0.1);
}

auto openness_case(benchmark::State& state) -> void {
    const auto cells = cells_of(state);
    const std::array solids{
        Ground{.rise = 0.0F, .wave = 0.0F}.solid(1U), test::meshes::sheet(cells, cells, [](float u, float v) static { return packed_float3{.x = 0.0F, .y = 80.0F * u - 40.0F, .z = shelter * v}; })
    };
    const mesh_openness sky{.toward = {.z = 1.0F}, .spread = 0.5F * std::numbers::pi_v<float>, .reach = 0.0F, .error = 0.01F, .space = mesh_space_raster};
    std::vector<packed_float4> open(static_cast<std::size_t>(state.range(1)));
    std::vector<float> received(open.size());
    const auto look = [&](const Bake& bake) {
        const auto places = test::meshes::charted(*bake.charts.atlas, bake.whole(), *bake.stage.scene, 0.1F);
        return mesh_openness_measure(&places, &sky, nullptr, nullptr, open.data(), received.data());
    };
    const auto error = [&](const Bake& bake) {
        return mean(std::views::indices(std::size_t{bake.side}) | std::views::transform([&](std::size_t column) {
            const float away = bake.column(column);
            const double seen = 0.5 * (1.0 + static_cast<double>(away / std::hypot(away, shelter)));
            return std::abs(mean(received | std::views::drop(column) | std::views::stride(static_cast<std::ptrdiff_t>(bake.side))) - seen);
        }));
    };
    over_texels(state, baked(solids, state.range(1)), look, 0.01, error);
}

auto brush_case(benchmark::State& state) -> void {
    constexpr mesh_window under{.x = 96U, .y = 96U, .width = 64U, .height = 64U};
    constexpr Ground ground{.rise = 0.25F, .wave = 0.1F};
    const std::array solids{ground.solid(cells_of(state))};
    const mesh_openness sky{.toward = {.z = 1.0F}, .spread = 0.5F * std::numbers::pi_v<float>, .reach = 0.0F, .error = 0.02F, .space = mesh_space_raster};
    const auto look = [&](const Bake& bake, const mesh_window& window, std::vector<float>& received) {
        const auto places = test::meshes::charted(*bake.charts.atlas, window, *bake.stage.scene);
        received.resize(std::size_t{window.width} * window.height);
        return mesh_openness_measure(&places, &sky, nullptr, nullptr, nullptr, received.data());
    };
    std::vector<float> painted;
    const auto error = [&](const Bake& bake) {
        std::vector<float> whole;
        verify(state, mesh_status_done, look(bake, bake.whole(), whole));
        return mean(std::views::indices(painted.size()) | std::views::transform([&](std::size_t index) {
            const auto row = under.y + index / under.width;
            return std::abs(painted[index] - whole[row * bake.side + under.x + index % under.width]);
        }));
    };
    over_texels(state, baked(solids, sites[1]), [&](const Bake& bake) { return look(bake, under, painted); }, 0.0, error);
}

auto drainage_case(benchmark::State& state) -> void {
    constexpr Ground ground{.rise = 0.25F, .wave = 0.1F};
    const std::array solids{ground.solid(cells_of(state))};
    const mesh_rain rain{.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.0F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F};
    std::vector<packed_float2> runoff(static_cast<std::size_t>(state.range(1)));
    const auto flow = [&](const Bake& bake) {
        const auto places = test::meshes::charted(*bake.charts.atlas, bake.whole());
        mesh_drainage* made{};
        const auto status = mesh_drainage_create(bake.stage.scene.get(), &rain, nullptr, nullptr, nullptr, &made);
        const std::unique_ptr<mesh_drainage, test::meshes::Release> drainage{made};
        return status == mesh_status_done ? mesh_drainage_measure(drainage.get(), &places, 0.01F, nullptr, nullptr, runoff.data(), nullptr, nullptr, nullptr) : status;
    };
    const auto error = [&](const Bake& bake) {
        return mean(std::views::indices(std::size_t{bake.side}) | std::views::transform([&](std::size_t row) {
            const auto first = row * bake.side;
            const double fallen = static_cast<double>(extent) * (static_cast<double>(row) + 0.5) / bake.side;
            const auto crossing = [&](std::size_t index) { return runoff[index].y * std::hypot(1.0F, ground.slope(bake.column(index))); };
            return std::abs(mean(std::views::iota(first, first + bake.side) | std::views::transform(crossing)) - fallen) / static_cast<double>(extent);
        }));
    };
    over_texels(state, baked(solids, state.range(1)), flow, 0.02, error);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    const auto whole = [](benchmark::Benchmark& registered) {
        registered.ArgName("triangles")->Arg(part_triangles)->Arg(triangles[0])->Arg(triangles[1])->Unit(benchmark::kMillisecond)->UseRealTime();
    };
    whole(*benchmark::RegisterBenchmark("meshes/shape", shape_case));
    whole(*benchmark::RegisterBenchmark("meshes/clusters", clusters_case));
    whole(*benchmark::RegisterBenchmark("meshes/brush", brush_case));
    const auto sized = [](benchmark::Benchmark& registered) {
        registered.ArgNames({"triangles", "sites"})->Args({triangles[0], sites[0]})->Args({triangles[1], sites[0]})->Args({triangles[0], sites[1]})->Unit(benchmark::kMillisecond)->UseRealTime();
    };
    sized(*benchmark::RegisterBenchmark("meshes/sites", sites_case));
    sized(*benchmark::RegisterBenchmark("meshes/curvature", curvature_case));
    sized(*benchmark::RegisterBenchmark("meshes/openness", openness_case));
    sized(*benchmark::RegisterBenchmark("meshes/drainage", drainage_case));
}

}
