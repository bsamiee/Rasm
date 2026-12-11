#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"
#include "rhino/core/callbacks.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace {

using rasm::bench::Deterministic_lcg;
using rasm::bench::digest_seed;
using rasm::bench::mix_f64;
using rasm::bench::mix_u64;
using rasm::bench::Pmu_scope;
using rasm::bench::Scoped_measurement_pause;
using rasm::bench::verify_oracle;
using rasm::rhino::scene::build;
using rasm::rhino::scene::device_of;
using rasm::rhino::scene::Evaluation;
using rasm::rhino::scene::List;
using rasm::rhino::scene::List_snapshot;
using rasm::rhino::scene::pick;
using rasm::rhino::scene::Placement;
using rasm::rhino::scene::Primitive;
using rasm::rhino::scene::Primitive_cache;
using rasm::rhino::scene::projection_of;
using rasm::rhino::scene::Reader;
using rasm::rhino::scene::Rows;
using rasm::rhino::scene::Selection;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t sdk_pipeline_seed = 0x5D60'2026U;
constexpr std::size_t pick_pointer_count = 256U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto place(ON_3dPoint point) noexcept -> rasm_rhino_place { return {.x = {.constant = point.x, .program = {}}, .y = {.constant = point.y, .program = {}}, .z = {.constant = point.z, .program = {}}}; }

template <ON::view_projection Projection>
auto make_viewport() -> ON_Viewport {
    ON_Viewport viewport;
    bool configured = viewport.SetProjection(Projection) && viewport.SetCameraLocation(ON_3dPoint{45.0, -55.0, 38.0}) && viewport.SetCameraDirection(ON_3dVector{-45.0, 55.0, -38.0})
                      && viewport.SetCameraUp(ON_3dVector::ZAxis)
                      && (Projection == ON::perspective_view ? viewport.SetFrustum(-1.6, 1.6, -0.9, 0.9, 1.0, 400.0) : viewport.SetFrustum(-80.0, 80.0, -45.0, 45.0, 1.0, 400.0))
                      && viewport.SetScreenPort(0, 1920, 1080, 0, 0, 1);
    benchmark::DoNotOptimize(configured);
    return viewport;
}

auto primitive_digest(std::span<const Primitive_cache> caches) -> std::uint64_t {
    return std::ranges::fold_left(caches, digest_seed, [](std::uint64_t digest, const Primitive_cache& cache) {
        return cache.strokes.empty()
                   ? 0U
                   : std::ranges::fold_left(cache.strokes, mix_u64(digest, cache.fill ? static_cast<std::uint64_t>(cache.fill->LoopCount()) : 0U), [](std::uint64_t held, const auto& stroke) {
                         const auto point = stroke.curve->PointAt(stroke.curve->Domain().Mid());
                         return mix_f64(mix_f64(mix_f64(held, point.x), point.y), point.z);
                     });
    });
}

auto primitive_builds_bench(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{sdk_pipeline_seed ^ count};
    Rows rows{};
    rows.parts.resize(1U);
    rows.parts.front().primitives.count = count;
    rows.primitives = std::views::iota(0U, count)
                      | std::views::transform([&](std::uint32_t index) {
                            const auto origin = place(ON_3dPoint{lcg.next_signed_unit() * 40.0, lcg.next_signed_unit() * 40.0, lcg.next_signed_unit() * 20.0});
                            const double angle = lcg.next_unit() * ON_2PI;
                            const double outer = 2.5 + (lcg.next_unit() * 4.0);
                            const double extent = 0.5 + (lcg.next_unit() * (ON_2PI - 0.6));
                            const rasm_rhino_plane plane{
                                .origin = {},
                                .xaxis = {.x = std::cos(angle), .y = std::sin(angle), .z = 0.0},
                                .yaxis = {.x = -std::sin(angle), .y = std::cos(angle), .z = 0.0},
                                .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
                                .equation = {0.0, 0.0, 1.0, 0.0},
                            };
                            const std::array inner{outer, 0.5 * outer, 0.0};
                            return Primitive{
                                .shape =
                                    rasm_rhino_sector{
                                        .plane = plane,
                                        .origin = origin,
                                        .inner = {.constant = inner[index % inner.size()], .program = {}},
                                        .outer = {.constant = outer, .program = {}},
                                        .from = {},
                                        .to = {.constant = extent, .program = {}},
                                        .start_arrow = 0,
                                        .end_arrow = 0,
                                    },
                            };
                        })
                      | std::ranges::to<std::vector>();
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    evaluation.built.resize(count);
    const Reader reader{list, evaluation, 0U};
    const auto build_all = [&] { std::ranges::for_each(std::views::iota(0U, count), [&](std::uint32_t primitive) { build(reader, primitive); }); };
    build_all();
    const auto valid = [&] {
        return std::ranges::all_of(evaluation.built, [](const Primitive_cache& cache) {
            return !cache.strokes.empty() && std::ranges::all_of(cache.strokes, [](const auto& stroke) { return stroke.curve && stroke.curve->IsValid(); });
        });
    };
    if (!valid()) {
        state.SkipWithError("Production primitive fixture did not build all curves");
        return;
    }
    const auto expected_digest = primitive_digest(evaluation.built);
    {
        Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            {
                const Scoped_measurement_pause pause{state, pmu};
                evaluation.built.clear();
                evaluation.built.resize(count);
            }
            build_all();
            benchmark::DoNotOptimize(evaluation.built.data());
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state, valid() && expected_digest != 0U && primitive_digest(evaluation.built) == expected_digest, "Production primitive build oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

template <ON::view_projection Projection>
auto hit_testing_bench(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{sdk_pipeline_seed ^ count ^ static_cast<std::uint32_t>(Projection)};
    CRhinoViewport viewport;
    const auto vp = make_viewport<Projection>();
    if (!viewport.SetVP(vp, false, false)) {
        state.SkipWithError("Rhino viewport could not be initialized");
        return;
    }
    ON_Xform world_to_screen;
    if (!viewport.VP().GetXform(ON::world_cs, ON::screen_cs, world_to_screen)) {
        state.SkipWithError("Rhino viewport screen transform unavailable");
        return;
    }
    Rows rows{};
    rows.styles.resize(1U);
    rows.styles.front().pickbox_radius = 16.0;
    rows.parts.resize(count);
    std::ranges::for_each(std::views::zip(std::views::iota(0U, count), rows.parts), [](auto entry) {
        auto [part, row] = entry;
        row.primitives = {.first = part, .count = 1U};
        row.group = part;
        row.frame_kind = rasm_rhino_frame_kind_model;
    });
    rows.facts.resize(count);
    rows.primitives.assign(count, Primitive{.shape = rasm_rhino_place{}});
    List list{rasm::rhino::Registration{rasm_rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    list.marked.resize(count);
    list.evaluations.resize(1U);
    Evaluation& evaluation = list.evaluations.front();
    evaluation.dpi = 1.0;
    evaluation.viewport = viewport.RuntimeSerialNumber();
    evaluation.built.resize(count);
    evaluation.placements = std::views::iota(0U, count)
                            | std::views::transform([&lcg](std::uint32_t) {
                                  const ON_3dPoint origin{lcg.next_signed_unit() * 35.0, lcg.next_signed_unit() * 35.0, lcg.next_signed_unit() * 18.0};
                                  const ON_Xform xform = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin);
                                  return Placement{.xform = xform, .sized = xform, .inverse = xform.Inverse(), .origin = origin, .shown = 1.0, .opacity = 1.0, .copies = 1U, .visible = true};
                              })
                            | std::ranges::to<std::vector>();
    const auto pointers = std::views::indices(pick_pointer_count)
                          | std::views::transform([&](std::size_t index) {
                                const ON_3dPoint projected = world_to_screen * evaluation.placements[index % count].origin;
                                return ON_2dPoint{projected.x, projected.y};
                            })
                          | std::ranges::to<std::vector>();
    const auto run = [&] {
        return std::ranges::fold_left(pointers, std::pair{digest_seed, std::size_t{}}, [&](auto held, ON_2dPoint pointer) {
            const auto hit = pick(list, viewport, pointer, Selection{});
            return std::pair{mix_u64(held.first, hit ? hit->part + 1U : 0U), held.second + static_cast<std::size_t>(hit.has_value())};
        });
    };
    const auto expected = run();
    if (expected.second != pointers.size()) {
        state.SkipWithError("Rhino hit test missed a projected fixture point");
        return;
    }
    std::pair<std::uint64_t, std::size_t> last{};
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            last = run();
            benchmark::DoNotOptimize(last);
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state, last == expected, "Production Rhino hit testing oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count * pick_pointer_count));
    state.SetComplexityN(state.range(0));
}

auto projection_bench(benchmark::State& state) -> void {
    const auto width = static_cast<int>(state.range(0));
    const auto height = static_cast<int>(state.range(1));
    Rows rows{};
    rows.parts.resize(1U);
    rows.parts.front().frame_kind = rasm_rhino_frame_kind_screen;
    rows.facts.resize(1U);
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    const Reader reader{list, evaluation, 0U};
    const ON_4iRect rect{0, 0, width, height};
    const auto project = [&] { return device_of(projection_of(reader, rect, rect), ON_Xform::IdentityTransformation); };
    const auto expected = project();
    std::optional<ON_Xform> last{};
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            last = project();
            benchmark::DoNotOptimize(last);
        }
    }
    verify_oracle(state, expected && last && *last == *expected, "Production display projection oracle mismatch");
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 4>{
            benchmark::RegisterBenchmark("RhinoSdk/PrimitiveBuilds", primitive_builds_bench)->Arg(1000)->Arg(10000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoSdk/HitTestingPerspective", hit_testing_bench<ON::perspective_view>)->Arg(200)->Arg(2000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoSdk/HitTestingOrtho", hit_testing_bench<ON::parallel_view>)->Arg(200)->Arg(2000)->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoSdk/DisplayProjection", projection_bench)->Args({512, 512})->Args({1920, 1080})->Unit(benchmark::kNanosecond),
        };
    });
}
