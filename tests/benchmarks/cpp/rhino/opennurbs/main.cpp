#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>
#include <opennurbs.h>
#include <opennurbs_archive.h>
#include <opennurbs_extensions.h>
#include <opennurbs_mesh.h>
#include <opennurbs_model_component.h>
#include <opennurbs_nurbscurve.h>
#include <opennurbs_nurbssurface.h>
#include <opennurbs_point.h>
#include <opennurbs_rtree.h>
#include <opennurbs_system.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <mdspan>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"

namespace {

using rasm::bench::Deterministic_lcg;
using rasm::bench::digest_seed;
using rasm::bench::mix_f64;
using rasm::bench::Pmu_scope;
using rasm::bench::Scoped_measurement_pause;
using rasm::bench::shuffled_indices;
using rasm::bench::verify_oracle;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Distribution : std::uint8_t {
    uniform,
    clustered,
};
enum class Grid : std::uint8_t {
    regular,
    jittered,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t opennurbs_seed = 0x0FE4'2026U;
constexpr std::size_t curve_cv_count = 200U;
constexpr std::size_t curve_eval_count = 100'000U;
constexpr std::size_t shuffled_curve_pool = 1'000U;
constexpr std::size_t rtree_query_count = 5'000U;

// --- [MODELS] --------------------------------------------------------------------------

struct Box_record {
    std::array<double, 3> min_pt{};
    std::array<double, 3> max_pt{};
};

struct Search_context {
    std::uint64_t hits{0U};
    std::uint64_t id_xor{0U};
};

struct Curve_lookup {
    std::uint32_t curve_index{0U};
    std::uint32_t reserved{0U};
    double parameter{0.0};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Distribution distribution>
auto make_boxes(std::size_t count) -> std::vector<Box_record> {
    Deterministic_lcg lcg{opennurbs_seed ^ (distribution == Distribution::clustered ? 0xC105'7E2DU : 0x00F0'1234U) ^ static_cast<std::uint32_t>(count)};
    constexpr std::array<std::array<double, 3>, 8> centers{
        {
            {-60.0, -60.0, -20.0},
            {-60.0, 60.0, 20.0},
            {60.0, -60.0, 20.0},
            {60.0, 60.0, -20.0},
            {0.0, 0.0, 0.0},
            {30.0, -30.0, 40.0},
            {-30.0, 30.0, -40.0},
            {15.0, 45.0, 10.0},
        },
    };
    return std::views::indices(count)
           | std::views::transform([&](std::size_t index) noexcept {
                 const auto& anchor = centers[index % centers.size()];
                 const double spread = distribution == Distribution::clustered ? 6.0 : 120.0;
                 const double cx = (distribution == Distribution::clustered ? anchor[0] : 0.0) + (lcg.next_signed_unit() * spread);
                 const double cy = (distribution == Distribution::clustered ? anchor[1] : 0.0) + (lcg.next_signed_unit() * spread);
                 const double cz = (distribution == Distribution::clustered ? anchor[2] : 0.0) + (lcg.next_signed_unit() * spread);
                 const double hx = 0.25 + (lcg.next_unit() * 2.5);
                 const double hy = 0.25 + (lcg.next_unit() * 2.5);
                 const double hz = 0.25 + (lcg.next_unit() * 2.5);
                 return Box_record{
                     .min_pt = {cx - hx, cy - hy, cz - hz},
                     .max_pt = {cx + hx, cy + hy, cz + hz},
                 };
             })
           | std::ranges::to<std::vector>();
}

template <Distribution distribution>
auto make_rtree_queries(std::size_t count) -> std::vector<Box_record> {
    Deterministic_lcg lcg{opennurbs_seed ^ (distribution == Distribution::clustered ? 0x9988'7766U : 0x5544'3322U)};
    return std::views::indices(count)
           | std::views::transform([&](std::size_t) noexcept {
                 const double spread = distribution == Distribution::clustered ? 65.0 : 115.0;
                 const double cx = lcg.next_signed_unit() * spread;
                 const double cy = lcg.next_signed_unit() * spread;
                 const double cz = lcg.next_signed_unit() * (distribution == Distribution::clustered ? 45.0 : 115.0);
                 const double radius = distribution == Distribution::clustered ? 8.0 : 12.0;
                 return Box_record{
                     .min_pt = {cx - radius, cy - radius, cz - radius},
                     .max_pt = {cx + radius, cy + radius, cz + radius},
                 };
             })
           | std::ranges::to<std::vector>();
}

extern "C" {

static bool rtree_visit_callback(void* const context_raw, ON__INT_PTR element_id) noexcept {
    auto* const context = static_cast<Search_context*>(context_raw);
    context->hits += 1U;
    context->id_xor ^= static_cast<std::uint64_t>(element_id);
    return true;
}
}

auto insert_boxes(ON_RTree& tree, std::span<const Box_record> boxes) -> std::size_t {
    return std::ranges::fold_left(std::views::zip(std::views::indices(boxes.size()), boxes), std::size_t{}, [&tree](std::size_t count, auto entry) {
        const auto [index, box] = entry;
        return count + static_cast<std::size_t>(tree.Insert(box.min_pt.data(), box.max_pt.data(), static_cast<int>(index)));
    });
}

auto search_boxes(ON_RTree& tree, std::span<const Box_record> queries) -> std::pair<Search_context, std::size_t> {
    Search_context found{};
    const auto completed = std::ranges::fold_left(queries, std::size_t{}, [&tree, &found](std::size_t count, const Box_record& query) {
        return count + static_cast<std::size_t>(tree.Search(query.min_pt.data(), query.max_pt.data(), rtree_visit_callback, &found));
    });
    return {found, completed};
}

template <Distribution distribution>
auto rtree_build(benchmark::State& state) -> void {
    const auto box_count = static_cast<std::size_t>(state.range(0));
    const auto boxes = make_boxes<distribution>(box_count);
    std::optional<ON_RTree> tree{std::in_place};
    std::size_t inserted{};
    {
        Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            {
                const Scoped_measurement_pause pause{state, pmu};
                tree.emplace();
            }
            inserted = insert_boxes(*tree, boxes);
            benchmark::DoNotOptimize(inserted);
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state, inserted == box_count && tree->ElementCount() == static_cast<int>(box_count), "ON_RTree build element count mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(box_count));
    state.SetComplexityN(state.range(0));
}

template <Distribution distribution>
auto rtree_query(benchmark::State& state) -> void {
    const auto box_count = static_cast<std::size_t>(state.range(0));
    const auto boxes = make_boxes<distribution>(box_count);
    const auto queries = make_rtree_queries<distribution>(rtree_query_count);
    ON_RTree tree;
    verify_oracle(state, insert_boxes(tree, boxes) == box_count, "ON_RTree query fixture insert failed");
    const auto [expected, completed] = search_boxes(tree, queries);
    std::pair<Search_context, std::size_t> last{};
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            last = search_boxes(tree, queries);
            benchmark::DoNotOptimize(last);
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state,
                  completed == rtree_query_count && last.second == completed && expected.hits > 0U && last.first.hits == expected.hits && last.first.id_xor == expected.id_xor,
                  "ON_RTree query oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(rtree_query_count));
    state.SetComplexityN(state.range(0));
}

auto make_nurbs_curve(std::size_t cv_count, Deterministic_lcg& lcg) -> ON_NurbsCurve {
    ON_3dPointArray points{static_cast<int>(cv_count)};
    for (const std::size_t index : std::views::indices(cv_count)) {
        const double angle = static_cast<double>(index) * 0.17;
        const double radius = 10.0 + (2.5 * std::sin(angle * 0.5)) + (lcg.next_signed_unit() * 0.75);
        points.Append(ON_3dPoint{radius * std::cos(angle), radius * std::sin(angle), (static_cast<double>(index) * 0.25) + lcg.next_signed_unit()});
    }
    ON_NurbsCurve curve;
    bool built = curve.CreateClampedUniformNurbs(3, 4, points.Count(), points.Array());
    benchmark::DoNotOptimize(built);
    return curve;
}

auto nurbs_curve_eval_sorted(benchmark::State& state) -> void {
    Deterministic_lcg lcg{opennurbs_seed ^ 0xC07E'0001U};
    const ON_NurbsCurve curve = make_nurbs_curve(curve_cv_count, lcg);
    const ON_Interval domain = curve.Domain();
    const std::vector<double> params =
        std::views::indices(curve_eval_count)
        | std::views::transform([domain](std::size_t index) noexcept { return domain.ParameterAt(static_cast<double>(index) / static_cast<double>(curve_eval_count - 1U)); })
        | std::ranges::to<std::vector>();
    const auto run_eval = [&] noexcept {
        return std::ranges::fold_left(params, digest_seed, [&curve](std::uint64_t acc, double param) noexcept {
            std::array<double, 6> der{};
            const bool ok = curve.Evaluate(param, 1, 3, der.data());
            return ok ? mix_f64(mix_f64(mix_f64(acc, der[0]), der[1]), der[2]) : acc;
        });
    };
    const std::uint64_t expected_digest = run_eval();
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = run_eval();
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, curve.IsValid() && last_digest == expected_digest && expected_digest != digest_seed, "ON_NurbsCurve sorted eval oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(curve_eval_count));
}

auto nurbs_curve_eval_shuffled_1k(benchmark::State& state) -> void {
    Deterministic_lcg lcg{opennurbs_seed ^ 0xC07E'1000U};
    const std::vector<ON_NurbsCurve> curves =
        std::views::indices(shuffled_curve_pool) | std::views::transform([&lcg](std::size_t) { return make_nurbs_curve(curve_cv_count, lcg); }) | std::ranges::to<std::vector>();
    const std::vector<std::size_t> order = shuffled_indices(curve_eval_count, lcg);
    const std::vector<Curve_lookup> lookups = order
                                              | std::views::transform([&curves, &lcg](std::size_t slot) noexcept {
                                                    const auto curve_index = static_cast<std::uint32_t>(slot % curves.size());
                                                    const ON_Interval domain = curves[curve_index].Domain();
                                                    return Curve_lookup{.curve_index = curve_index, .parameter = domain.ParameterAt(lcg.next_unit())};
                                                })
                                              | std::ranges::to<std::vector>();
    const auto run_eval = [&] noexcept {
        return std::ranges::fold_left(lookups, digest_seed, [&curves](std::uint64_t acc, Curve_lookup lookup) noexcept {
            std::array<double, 6> der{};
            const bool ok = curves[lookup.curve_index].Evaluate(lookup.parameter, 1, 3, der.data());
            return ok ? mix_f64(mix_f64(mix_f64(acc, der[0]), der[1]), der[2]) : acc;
        });
    };
    const std::uint64_t expected_digest = run_eval();
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = run_eval();
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, last_digest == expected_digest && expected_digest != digest_seed, "ON_NurbsCurve shuffled 1k eval oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(curve_eval_count));
}

auto build_and_eval_cage(std::mdspan<const ON_3dPoint, std::dextents<std::size_t, 3>> readonly_grid, std::size_t side, int order) -> std::uint64_t {
    ON_NurbsCage cage;
    const bool created =
        cage.Create(ON_BoundingBox{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{10.0, 10.0, 10.0}}, order, order, order, static_cast<int>(side), static_cast<int>(side), static_cast<int>(side));
    if (!created) {
        return 0U;
    }
    for (const std::size_t ix : std::views::indices(side)) {
        for (const std::size_t iy : std::views::indices(side)) {
            for (const std::size_t iz : std::views::indices(side)) {
                bool set_ok = cage.SetCV(static_cast<int>(ix), static_cast<int>(iy), static_cast<int>(iz), readonly_grid[ix, iy, iz]);
                benchmark::DoNotOptimize(set_ok);
            }
        }
    }
    const ON_Interval du = cage.Domain(0);
    const ON_Interval dv = cage.Domain(1);
    const ON_Interval dw = cage.Domain(2);
    constexpr std::size_t eval_side = 16U;
    constexpr std::size_t eval_total = eval_side * eval_side * eval_side;
    constexpr double inv_eval = 1.0 / static_cast<double>(eval_side - 1U);
    return std::ranges::fold_left(std::views::indices(eval_total), digest_seed, [&](std::uint64_t acc, std::size_t sample) noexcept {
        const std::size_t iu = sample % eval_side;
        const std::size_t iv = (sample / eval_side) % eval_side;
        const std::size_t iw = sample / (eval_side * eval_side);
        const ON_3dPoint pt = cage.PointAt(du.ParameterAt(static_cast<double>(iu) * inv_eval), dv.ParameterAt(static_cast<double>(iv) * inv_eval), dw.ParameterAt(static_cast<double>(iw) * inv_eval));
        return mix_f64(mix_f64(mix_f64(acc, pt.x), pt.y), pt.z);
    });
}

auto nurbs_cage_mdspan(benchmark::State& state) -> void {
    const auto side = static_cast<std::size_t>(state.range(0));
    const auto order = static_cast<int>(std::ranges::min(side, std::size_t{4U}));
    Deterministic_lcg lcg{opennurbs_seed ^ 0xCA6E'0000U ^ static_cast<std::uint32_t>(side)};
    std::vector<ON_3dPoint> control_storage(side * side * side);
    const std::mdspan<ON_3dPoint, std::dextents<std::size_t, 3>> grid{control_storage.data(), side, side, side};
    const double inv = side > 1U ? 1.0 / static_cast<double>(side - 1U) : 1.0;
    for (const std::size_t ix : std::views::indices(side)) {
        for (const std::size_t iy : std::views::indices(side)) {
            for (const std::size_t iz : std::views::indices(side)) {
                const auto jitter = lcg.next_perturbation(0.08);
                grid[ix, iy, iz] = ON_3dPoint{
                    (static_cast<double>(ix) * inv * 10.0) + jitter.dx,
                    (static_cast<double>(iy) * inv * 10.0) + jitter.dy,
                    (static_cast<double>(iz) * inv * 10.0) + jitter.dz,
                };
            }
        }
    }
    const std::mdspan<const ON_3dPoint, std::dextents<std::size_t, 3>> readonly_grid{control_storage.data(), side, side, side};
    constexpr std::size_t eval_side = 16U;
    constexpr std::size_t eval_total = eval_side * eval_side * eval_side;
    const std::uint64_t expected_digest = build_and_eval_cage(readonly_grid, side, order);
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = build_and_eval_cage(readonly_grid, side, order);
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, expected_digest != 0U && last_digest == expected_digest, "ON_NurbsCage mdspan oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(eval_total));
    const auto complexity_side = static_cast<benchmark::ComplexityN>(side);
    state.SetComplexityN(complexity_side * complexity_side * complexity_side);
}

template <Grid grid>
auto make_grid_mesh(std::size_t side, Deterministic_lcg& lcg) -> ON_Mesh {
    const std::size_t vert_count = side * side;
    const std::size_t quad_count = (side - 1U) * (side - 1U);
    ON_Mesh mesh{static_cast<int>(quad_count), static_cast<int>(vert_count), false, false};
    for (const std::size_t row : std::views::indices(side)) {
        for (const std::size_t col : std::views::indices(side)) {
            const auto vert_index = static_cast<int>((row * side) + col);
            const auto dx = static_cast<double>(col);
            const auto dy = static_cast<double>(row);
            const auto dz = static_cast<double>((row + col) % 5U);
            const auto point = [&] {
                if constexpr (grid == Grid::jittered) {
                    const auto jitter = lcg.next_perturbation(0.25);
                    return ON_3dPoint{dx + jitter.dx, dy + jitter.dy, dz + jitter.dz};
                } else {
                    return ON_3dPoint{dx, dy, dz};
                }
            }();
            bool ok = mesh.SetVertex(vert_index, point);
            benchmark::DoNotOptimize(ok);
        }
    }
    for (const std::size_t row : std::views::indices(side - 1U)) {
        for (const std::size_t col : std::views::indices(side - 1U)) {
            const auto quad_index = static_cast<int>((row * (side - 1U)) + col);
            const auto v0 = static_cast<int>((row * side) + col);
            const auto v1 = v0 + 1;
            const auto v2 = static_cast<int>(((row + 1U) * side) + col + 1U);
            const auto v3 = static_cast<int>(((row + 1U) * side) + col);
            bool ok = mesh.SetQuad(quad_index, v0, v1, v2, v3);
            benchmark::DoNotOptimize(ok);
        }
    }
    bool normals = mesh.ComputeVertexNormals();
    benchmark::DoNotOptimize(normals);
    return mesh;
}

auto mesh_topology_build(benchmark::State& state) -> void {
    const auto side = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{opennurbs_seed ^ 0x7090'0000U ^ static_cast<std::uint32_t>(side)};
    ON_Mesh mesh = make_grid_mesh<Grid::jittered>(side, lcg);
    const auto expected_verts = static_cast<int>(side * side);
    const auto expected_edges = static_cast<int>(2U * side * (side - 1U));
    int last_verts = 0;
    int last_edges = 0;
    {
        Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            {
                const Scoped_measurement_pause pause{state, pmu};
                mesh.DestroyTopology();
            }
            const ON_MeshTopology& topology = mesh.Topology();
            last_verts = topology.TopVertexCount();
            last_edges = topology.TopEdgeCount();
            benchmark::DoNotOptimize(last_verts);
            benchmark::DoNotOptimize(last_edges);
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state, last_verts == expected_verts && last_edges == expected_edges, "ON_MeshTopology vertex/edge Euler invariant mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(side * side));
    const auto complexity_side = static_cast<benchmark::ComplexityN>(side);
    state.SetComplexityN(complexity_side * complexity_side);
}

template <Grid grid>
auto archive_3dm_write(benchmark::State& state) -> void {
    const auto mesh_count = static_cast<std::size_t>(state.range(0));
    constexpr std::size_t mesh_side = 100U;
    Deterministic_lcg lcg{opennurbs_seed ^ 0x3D3A'1111U ^ static_cast<std::uint32_t>(mesh_count)};
    ONX_Model model;
    for (std::size_t idx = 0U; idx < mesh_count; ++idx) {
        auto mesh = std::make_unique<ON_Mesh>(make_grid_mesh<grid>(mesh_side, lcg));
        const ON_ModelComponentReference ref = model.AddManagedModelGeometryComponent(mesh.release(), nullptr);
        verify_oracle(state, !ref.IsEmpty(), "Failed to add mesh to ONX_Model");
    }
    const auto serialize_once = [&model] -> std::size_t {
        ON_Write3dmBufferArchive archive{0U, 0U, 80, ON::Version()};
        const bool ok = model.Write(archive, 80, nullptr);
        return ok ? archive.SizeOfArchive() : 0U;
    };
    const std::size_t expected_size = serialize_once();
    std::size_t last_size = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::size_t size = serialize_once();
            benchmark::DoNotOptimize(size);
            benchmark::ClobberMemory();
            last_size = size;
        }
    }
    verify_oracle(state, expected_size > 0U && last_size == expected_size, "ON_WriteBufferArchive .3dm size oracle mismatch");
    state.SetBytesProcessed(state.iterations() * static_cast<std::int64_t>(expected_size));
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(mesh_count));
    state.SetComplexityN(state.range(0));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 10>{
            benchmark::RegisterBenchmark("OpenNURBS/RTreeBuildUniform", rtree_build<Distribution::uniform>)->Arg(1000)->Arg(50000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oNLogN),
            benchmark::RegisterBenchmark("OpenNURBS/RTreeBuildClustered", rtree_build<Distribution::clustered>)->Arg(1000)->Arg(50000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oNLogN),
            benchmark::RegisterBenchmark("OpenNURBS/RTreeQueryUniform", rtree_query<Distribution::uniform>)->Arg(1000)->Arg(50000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oAuto),
            benchmark::RegisterBenchmark("OpenNURBS/RTreeQueryClustered", rtree_query<Distribution::clustered>)->Arg(1000)->Arg(50000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oAuto),
            benchmark::RegisterBenchmark("OpenNURBS/NurbsCurveEvalSorted", nurbs_curve_eval_sorted)->Unit(benchmark::kMillisecond),
            benchmark::RegisterBenchmark("OpenNURBS/NurbsCurveEvalShuffled1k", nurbs_curve_eval_shuffled_1k)->Unit(benchmark::kMillisecond),
            benchmark::RegisterBenchmark("OpenNURBS/NurbsCageMdspan", nurbs_cage_mdspan)->Arg(4)->Arg(16)->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("OpenNURBS/MeshTopologyBuild", mesh_topology_build)->Arg(100)->Arg(300)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("OpenNURBS/Archive3dmWriteJittered", archive_3dm_write<Grid::jittered>)->Arg(10)->Arg(50)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("OpenNURBS/Archive3dmWriteRegularGrid", archive_3dm_write<Grid::regular>)->Arg(10)->Arg(50)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
        };
    });
}
