#include <algorithm>
#include <array>
#include <cmath>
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

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "data/parameters/vectors.h"
#include "geometry/meshes/curvature.h"
#include "geometry/meshes/drainage.h"
#include "geometry/meshes/openness.h"
#include "geometry/meshes/scene.h"
#include "meshes/solids.hxx"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto extent = 4.0F;
constexpr auto shelter = 2.0F;

constexpr std::int64_t part_triangles = 512;
constexpr std::array<std::int64_t, 2> sites{65'536, 1'048'576};
constexpr std::array<std::int64_t, 2> triangles{131'072, 2'097'152};

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    float rise;
    float wave;

    static auto phase(float x) -> float { return 2.0F * std::numbers::pi_v<float> * x / extent; }

    auto height(float x, float y) const -> float { return rise * y + wave * std::cos(phase(x)); }

    auto slope(float x) const -> float { return -wave * phase(1.0F) * std::sin(phase(x)); }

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

    auto places() const -> mesh_places { return test::meshes::charted(*charts.atlas, whole()); }

    auto column(std::size_t index) const -> float { return extent * (static_cast<float>(index % side) + 0.5F) / static_cast<float>(side); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cells_of(const benchmark::State& state) -> std::uint32_t { return static_cast<std::uint32_t>(std::lround(std::sqrt(0.5 * static_cast<double>(state.range(0))))); }

auto mean(std::ranges::sized_range auto&& values) -> double {
    const auto total = std::ranges::fold_left(values, 0.0, [](double sum, auto value) static { return sum + static_cast<double>(value); });
    return total / static_cast<double>(std::ranges::size(values));
}

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Ground sloped{.rise = 0.25F, .wave = 0.1F};

auto over_texels(benchmark::State& state, std::span<const test::meshes::Solid> solids, std::int64_t count, const auto& work, double tolerance, const auto& error) -> void {
    const auto side = static_cast<std::uint32_t>(std::lround(std::sqrt(static_cast<double>(count))));
    const auto ok = [](mesh_status status) static { return status == mesh_status_done ? std::expected<void, mesh_status>{} : std::unexpected{status}; };
    const auto bake = test::meshes::staged(solids).and_then([&](test::meshes::Stage stage) {
        return test::meshes::charted(*stage.shapes.front(), side, side).transform([&](test::meshes::Chart_sheet charts) {
            return Bake{.stage = std::move(stage), .charts = std::move(charts), .side = side};
        });
    });
    const auto outcome = bake.and_then([&](const Bake& held) {
        return ok(std::invoke(work, held)).and_then([&] { return ok(measure(state, [&] { return std::invoke(work, held); })); }).transform([&] { return std::invoke(error, held); });
    });
    outcome ? verify(state, 0.0, *outcome, tolerance) : verify(state, mesh_status_done, outcome.error());
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto shape_case(benchmark::State& state) -> void {
    const auto cells = cells_of(state);
    const auto solid = sloped.solid(cells);
    const auto body = solid.body();
    const auto made = measure(state, [&] {
        const auto shape = test::meshes::created<mesh_shape>(mesh_shapes_create, &body, 1UZ, nullptr, nullptr, nullptr);
        const mesh_edge* edges{};
        const std::uint32_t* sides{};
        std::size_t count{};
        return shape && mesh_shape_edges_read(shape->get(), nullptr, nullptr, &edges, &count, &sides) == mesh_status_done ? count : 0UZ;
    });
    verify(state, std::size_t{cells} * (3UZ * cells + 2UZ), made);
}

auto sites_case(benchmark::State& state) -> void {
    std::vector<mesh_site> found(static_cast<std::size_t>(state.range(1)));
    const auto read = [&](const Bake& bake) {
        const auto places = bake.places();
        return mesh_sites_read(&places, mesh_space_scene, {}, nullptr, nullptr, found.data(), nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
    };
    over_texels(state, std::array{sloped.solid(cells_of(state))}, state.range(1), read, 1.0e-3, [&](const Bake&) { return 1.0 - mean(found | std::views::transform(&mesh_site::coverage)); });
}

auto curvature_case(benchmark::State& state) -> void {
    constexpr std::array radii{0.01F, 0.04F, 0.16F, 0.64F};
    std::vector<packed_float2> found(radii.size() * static_cast<std::size_t>(state.range(1)));
    const auto bend = [&](const Bake& bake) {
        const auto places = bake.places();
        return mesh_curvature_measure(&places, radii.data(), radii.size(), 0.01F, mesh_space_raster, nullptr, nullptr, found.data(), nullptr);
    };
    const auto error = [&](const Bake& bake) {
        return mean(std::views::indices(found.size()) | std::views::transform([&](std::size_t index) { return std::abs(found[index].x + found[index].y - sloped.curvature(bake.column(index))); }))
               / static_cast<double>(sloped.curvature(0.0F));
    };
    over_texels(state, std::array{sloped.solid(cells_of(state))}, state.range(1), bend, 0.1, error);
}

auto clusters_case(benchmark::State& state) -> void {
    constexpr auto radius = 0.04F;
    const std::array solids{sloped.solid(cells_of(state))};
    const mesh_site site{.body = 0U, .triangle = 0U, .weights = {0.3F, 0.3F}, .coverage = 1.0F};
    packed_float2 found{};
    std::expected<test::meshes::Stage, mesh_status> stage{std::unexpected{mesh_status_failed}};
    const auto status = measure(
        state,
        [&] {
            const auto measure_site = [&](const test::meshes::Stage& held) {
                const auto places = test::meshes::listed(*held.scene, std::span{&site, 1UZ});
                return mesh_curvature_measure(&places, &radius, 1UZ, 0.01F, mesh_space_scene, nullptr, nullptr, &found, nullptr);
            };
            return stage ? measure_site(*stage) : stage.error();
        },
        [&] { stage = test::meshes::staged(solids); });
    status == mesh_status_done ? verify(state, 1.0, static_cast<double>((found.x + found.y) / sloped.curvature(0.0F)), 0.1) : verify(state, mesh_status_done, status);
}

auto openness_case(benchmark::State& state) -> void {
    const auto cells = cells_of(state);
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
    over_texels(state,
        std::array{
            Ground{.rise = 0.0F, .wave = 0.0F}.solid(1U), test::meshes::sheet(cells, cells, [](float u, float v) static { return packed_float3{.x = 0.0F, .y = 80.0F * u - 40.0F, .z = shelter * v}; })
        },
        state.range(1),
        look,
        0.01,
        error);
}

auto brush_case(benchmark::State& state) -> void {
    constexpr mesh_window under{.x = 96U, .y = 96U, .width = 64U, .height = 64U};
    const mesh_openness sky{.toward = {.z = 1.0F}, .spread = 0.5F * std::numbers::pi_v<float>, .reach = 0.0F, .error = 0.02F, .space = mesh_space_raster};
    const auto look = [&](const Bake& bake, const mesh_window& window, std::span<float> received) {
        const auto places = test::meshes::charted(*bake.charts.atlas, window, *bake.stage.scene);
        return mesh_openness_measure(&places, &sky, nullptr, nullptr, nullptr, received.data());
    };
    std::vector<float> painted(std::size_t{under.width} * under.height);
    const auto error = [&](const Bake& bake) {
        std::vector<float> whole(std::size_t{bake.side} * bake.side);
        verify(state, mesh_status_done, look(bake, bake.whole(), whole));
        return mean(std::views::indices(painted.size()) | std::views::transform([&](std::size_t index) {
            const auto row = under.y + index / under.width;
            return std::abs(painted[index] - whole[row * bake.side + under.x + index % under.width]);
        }));
    };
    over_texels(state, std::array{sloped.solid(cells_of(state))}, sites[1], [&](const Bake& bake) { return look(bake, under, painted); }, 0.0, error);
}

auto drainage_case(benchmark::State& state) -> void {
    const mesh_rain rain{.up = {.z = 1.0F}, .fall = {}, .gusts = 0.0F, .spacing = 0.0F, .cling = 0.3F, .absorption = 0.0F, .splash = 0.0F, .rebound = 0.0F};
    std::vector<packed_float2> runoff(static_cast<std::size_t>(state.range(1)));
    const auto flow = [&](const Bake& bake) {
        const auto places = bake.places();
        const auto drainage = test::meshes::created<mesh_drainage>(mesh_drainage_create, bake.stage.scene.get(), &rain, nullptr, nullptr, nullptr);
        return drainage ? mesh_drainage_measure(drainage->get(), &places, 0.01F, nullptr, nullptr, runoff.data(), nullptr, nullptr, nullptr) : drainage.error();
    };
    const auto error = [&](const Bake& bake) {
        return mean(std::views::indices(std::size_t{bake.side}) | std::views::transform([&](std::size_t row) {
            const double fallen = static_cast<double>(extent) * (static_cast<double>(row) + 0.5) / bake.side;
            const auto crossing = [&](std::size_t column) { return runoff[row * bake.side + column].y * std::hypot(1.0F, sloped.slope(bake.column(column))); };
            return std::abs(mean(std::views::indices(std::size_t{bake.side}) | std::views::transform(crossing)) - fallen) / static_cast<double>(extent);
        }));
    };
    over_texels(state, std::array{sloped.solid(cells_of(state))}, state.range(1), flow, 0.02, error);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    const auto add = [](auto name, auto run) static { return benchmark::RegisterBenchmark(name, run)->Unit(benchmark::kMillisecond)->UseRealTime(); };
    std::ranges::for_each(std::array{std::pair{"meshes/shape", shape_case}, std::pair{"meshes/clusters", clusters_case}, std::pair{"meshes/brush", brush_case}},
        [&](const auto& row) { add(row.first, row.second)->ArgName("triangles")->Arg(part_triangles)->Arg(triangles[0])->Arg(triangles[1]); });
    std::ranges::for_each(
        std::array{std::pair{"meshes/sites", sites_case}, std::pair{"meshes/curvature", curvature_case}, std::pair{"meshes/openness", openness_case}, std::pair{"meshes/drainage", drainage_case}},
        [&](const auto& row) { add(row.first, row.second)->ArgNames({"triangles", "sites"})->Args({triangles[0], sites[0]})->Args({triangles[1], sites[0]})->Args({triangles[0], sites[1]}); });
}

}
