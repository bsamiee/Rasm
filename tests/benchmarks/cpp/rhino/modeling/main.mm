#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <optional>
#include <utility>

#include "bench/runner.hpp"
#include "cases.hpp"

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    const auto family = [](auto work, const auto& rows, const char* dimension, int first, int last, int scale) {
        std::ranges::for_each(
            rows, [&](const auto& row) { benchmark::RegisterBenchmark(row.first, work, row.second)->ArgName(dimension)->RangeMultiplier(scale)->Range(first, last)->Complexity(benchmark::oAuto); });
    };
    family(modeling::points_morph,
        std::array{
            std::pair{"modeling/points_morph/bend", modeling::Morph::bend},
            std::pair{"modeling/points_morph/flow", modeling::Morph::flow},
            std::pair{"modeling/points_morph/lattice", modeling::Morph::lattice},
        },
        "points",
        1000,
        1'000'000,
        10);
    family(modeling::field,
        std::array{
            std::pair{"modeling/mesh_field/voronoi", std::optional{rasm_rhino_mesh_field_voronoi}},
            std::pair{"modeling/mesh_field/topology_voronoi", std::optional{rasm_rhino_mesh_field_topology_voronoi}},
            std::pair{"modeling/mesh_field/gaussian", std::optional{rasm_rhino_mesh_field_gaussian}},
            std::pair{"modeling/mesh_field/gaussian_boundary", std::optional{rasm_rhino_mesh_field_gaussian_boundary}},
            std::pair{"modeling/mesh_field/dihedral_mean", std::optional{rasm_rhino_mesh_field_dihedral_mean}},
            std::pair{"modeling/mesh_field/dihedral_mean_boundary", std::optional{rasm_rhino_mesh_field_dihedral_mean_boundary}},
            std::pair{"modeling/mesh_field/laplacian_mean", std::optional{rasm_rhino_mesh_field_laplacian_mean}},
            std::pair{"modeling/mesh_field/laplacian", std::optional<rasm_rhino_mesh_field>{}},
        },
        "side",
        16,
        256,
        4);
    family(modeling::proximity, std::array{std::pair{"modeling/proximity/serial", false}, std::pair{"modeling/proximity/parallel", true}}, "side", 16, 256, 4);
    family(modeling::track, std::array{std::pair{"modeling/edge_slider_track/absolute", true}, std::pair{"modeling/edge_slider_track/relative", false}}, "edges", 8, 512, 4);
    benchmark::RegisterBenchmark("modeling/cage_refine", modeling::cage_refine)->ArgName("side")->RangeMultiplier(2)->Range(4, 32)->Complexity(benchmark::oAuto);
}
