#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"
#include "rhino/core/handles.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/viewport/state.hpp"

namespace {

using rasm::bench::Deterministic_lcg;
using rasm::bench::digest_seed;
using rasm::bench::mix_f64;
using rasm::bench::Pmu_scope;
using rasm::bench::verify_oracle;
using rasm::rhino::Refusal;
using rasm::rhino::scene::Change;
using rasm::rhino::scene::Clock;
using rasm::rhino::scene::evaluate;
using rasm::rhino::scene::Evaluation;
using rasm::rhino::scene::List_snapshot;
using rasm::rhino::scene::look_with;
using rasm::rhino::scene::Placement;
using rasm::rhino::scene::prepare_list_parts;
using rasm::rhino::scene::program_key;
using rasm::rhino::scene::Program_slot;
using rasm::rhino::scene::Reader;
using rasm::rhino::scene::Rows;
using rasm::rhino::scene::validate_list_rows;
using rasm::rhino::scene::Value;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Program : std::uint8_t {
    arithmetic,
    trig_placed,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t display_eval_seed = 0xD15E'2026U;
constexpr std::uint32_t coord_axes = 3U;

// --- [MODELS] --------------------------------------------------------------------------

struct Eval_context {
    List_snapshot list;
    Evaluation evaluation{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Program Kind>
auto make_eval_context(std::size_t expr_count) -> Eval_context {
    Deterministic_lcg lcg{display_eval_seed ^ (Kind == Program::trig_placed ? 0x7216'0000U : 0xA217'0000U) ^ static_cast<std::uint32_t>(expr_count)};
    Eval_context ctx{};
    Rows rows{};
    constexpr std::size_t comp_count = 64U;
    constexpr std::size_t part_count = 32U;
    ctx.list.values = std::views::indices(comp_count)
                      | std::views::transform([&lcg](std::size_t) noexcept {
                            return Value{
                                .current = 1.5 + (lcg.next_unit() * 6.0),
                                .initial = 1.2 + (lcg.next_unit() * 4.0),
                                .requested = 2.0 + (lcg.next_unit() * 5.0),
                            };
                        })
                      | std::ranges::to<std::vector>();
    ctx.evaluation.placements = std::views::indices(part_count)
                                | std::views::transform([&lcg](std::size_t index) {
                                      const double angle = static_cast<double>(index) * 0.21;
                                      const ON_Xform xf = ON_Xform::TranslationTransformation(lcg.next_signed_unit() * 4.0, lcg.next_signed_unit() * 4.0, lcg.next_signed_unit() * 2.0)
                                                          * ON_Xform::RotationTransformationFromAngleRadians(angle, ON_3dVector::ZAxis, ON_3dPoint::Origin);
                                      return Placement{
                                          .xform = xf,
                                          .sized = xf,
                                          .inverse = xf.Inverse(),
                                          .origin = ON_3dPoint{lcg.next_signed_unit() * 10.0, lcg.next_signed_unit() * 10.0, lcg.next_signed_unit() * 5.0},
                                          .state = static_cast<rasm_rhino_style_state>(index % 4U),
                                      };
                                  })
                                | std::ranges::to<std::vector>();
    ctx.evaluation.cell_inverses.assign(part_count, ON_Xform::DiagonalTransformation(0.5, 0.5, 1.0));
    rows.parts.resize(part_count);
    rows.parts[0].frame_kind = rasm_rhino_frame_kind_screen;
    ctx.evaluation.screen = ON_Xform::TranslationTransformation(960.0, 540.0, 0.0) * ON_Xform::DiagonalTransformation(48.0, -48.0, 1.0);
    ctx.evaluation.stack.assign(16U, 0.0);
    rows.scalars.reserve(expr_count);
    for (const std::size_t index : std::views::indices(expr_count)) {
        const auto c0 = static_cast<std::uint32_t>(index % comp_count);
        const auto c1 = static_cast<std::uint32_t>(((index * 7U) + 3U) % comp_count);
        const auto p0 = static_cast<std::uint32_t>(1U + (index % (part_count - 1U)));
        const auto first = static_cast<std::uint32_t>(rows.operations.size());
        if constexpr (Kind == Program::arithmetic) {
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c1, .axis = 0U, .kind = rasm_rhino_operation_kind_initial, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U});
            rows.operations.push_back(
                rasm_rhino_operation{.constant = 0.75 + (0.01 * static_cast<double>(index % 19U)), .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_multiply, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_requested, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_minimum, .reserved = 0U});
        } else {
            rows.operations.push_back(
                rasm_rhino_operation{.constant = 0.0, .component = p0, .axis = static_cast<std::uint32_t>(index % coord_axes), .kind = rasm_rhino_operation_kind_placed, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_cosine, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c1, .axis = 0U, .kind = rasm_rhino_operation_kind_requested, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_initial, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_sine, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_arctangent, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 2.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c1, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_logarithm, .reserved = 0U});
            rows.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U});
        }
        const auto count = static_cast<std::uint32_t>(rows.operations.size() - first);
        rows.scalars.push_back(rasm_rhino_scalar{.constant = 0.0, .program = rasm_rhino_range{.first = first, .count = count}});
    }
    ctx.evaluation.results.resize(expr_count);
    ctx.evaluation.stamps.resize(expr_count);
    ctx.evaluation.revision = 1U;
    std::ranges::for_each(std::views::zip(std::views::indices(expr_count), rows.scalars), [&](auto entry) {
        const auto [index, scalar] = entry;
        rows.programs.emplace(program_key(scalar.program), Program_slot{.slot = static_cast<std::uint32_t>(index), .relative = Kind == Program::trig_placed});
    });
    ctx.list.rows = std::make_shared<const Rows>(std::move(rows));
    return ctx;
}

template <Program Kind>
auto reference_eval_sum(const Eval_context& ctx) noexcept -> double {
    const std::size_t comp_count = ctx.list.values.size();
    const std::size_t part_count = ctx.evaluation.placements.size();
    return std::ranges::fold_left(std::views::indices(ctx.list.rows->scalars.size()), 0.0, [&](double acc, std::size_t index) noexcept {
        const std::size_t c0 = index % comp_count;
        const std::size_t c1 = ((index * 7U) + 3U) % comp_count;
        if constexpr (Kind == Program::arithmetic) {
            const double val = std::fmin((ctx.list.values[c0].current + ctx.list.values[c1].initial) * (0.75 + (0.01 * static_cast<double>(index % 19U))), ctx.list.values[c0].requested);
            return acc + val;
        }
        const std::size_t p0 = 1U + (index % (part_count - 1U));
        const ON_3dPoint pt = ctx.evaluation.placements[p0].origin;
        const ON_3dPoint placed = ctx.evaluation.placements[0].inverse * (ctx.evaluation.cell_inverses[0] * (ctx.evaluation.screen * pt));
        const double lhs = std::array{placed.x, placed.y, placed.z}[index % coord_axes] * std::cos(ctx.list.values[c0].current);
        const double rhs = ctx.list.values[c1].requested * std::sin(ctx.list.values[c0].initial);
        const double val = std::atan2(lhs, rhs) + (std::numbers::ln2 / std::log(ctx.list.values[c1].current));
        return acc + val;
    });
}

template <Program Kind>
auto bytecode_eval_bench(benchmark::State& state) -> void {
    const auto expr_count = static_cast<std::size_t>(state.range(0));
    Eval_context ctx = make_eval_context<Kind>(expr_count);
    const Reader reader{ctx.list, ctx.evaluation, 0U};
    const double expected_sum = reference_eval_sum<Kind>(ctx);
    double last_sum = 0.0;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            ++ctx.evaluation.revision;
            double total = std::ranges::fold_left(ctx.list.rows->scalars, 0.0, [&reader](double acc, const rasm_rhino_scalar& scalar) noexcept { return acc + evaluate(reader, scalar); });
            benchmark::DoNotOptimize(total);
            benchmark::ClobberMemory();
            last_sum = total;
        }
    }
    const double tolerance = 1.0e-11 * std::ranges::max(1.0, std::fabs(expected_sum));
    verify_oracle(state, std::isfinite(last_sum) && std::fabs(last_sum - expected_sum) <= tolerance, "Display bytecode evaluator oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(expr_count));
    state.SetComplexityN(state.range(0));
}

auto bezier_transition_bench(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{display_eval_seed ^ 0xBE21'0000U ^ static_cast<std::uint32_t>(count)};

    struct Active_transition {
        rasm_rhino_transition curve{};
        double elapsed{};
    };

    const std::vector<Active_transition> items = std::views::indices(count)
                                                 | std::views::transform([&lcg](std::size_t) noexcept {
                                                       const double seconds = 0.15 + (lcg.next_unit() * 0.45);
                                                       return Active_transition{
                                                           .curve =
                                                               rasm_rhino_transition{
                                                                   .seconds = seconds,
                                                                   .x1 = 0.1 + (lcg.next_unit() * 0.35),
                                                                   .y1 = lcg.next_unit() * 0.4,
                                                                   .x2 = 0.55 + (lcg.next_unit() * 0.35),
                                                                   .y2 = 0.6 + (lcg.next_unit() * 0.4),
                                                               },
                                                           .elapsed = seconds * (0.05 + (lcg.next_unit() * 0.90)),
                                                       };
                                                   })
                                                 | std::ranges::to<std::vector>();
    List_snapshot list{};
    Rows rows{};
    rows.parts.resize(count);
    rows.styles.resize(count);
    rows.facts.resize(count);
    list.changes.resize(count);
    Evaluation evaluation{};
    evaluation.placements.resize(count);
    const auto since = Clock::time_point{} + std::chrono::seconds{1};
    std::ranges::for_each(std::views::zip(std::views::indices(items.size()), items), [&](auto entry) {
        const auto [index, item] = entry;
        auto& style = rows.styles[static_cast<std::size_t>(index)];
        style.states[rasm_rhino_style_state_idle].width.constant = 0.0;
        style.states[rasm_rhino_style_state_hover].width.constant = 1.0;
        style.states[rasm_rhino_style_state_hover].transition = item.curve;
        list.changes[static_cast<std::size_t>(index)] = Change{.at = since, .from = rasm_rhino_style_state_idle, .to = rasm_rhino_style_state_hover};
        evaluation.placements[static_cast<std::size_t>(index)].shown = 1.0;
    });
    list.rows = std::make_shared<const Rows>(std::move(rows));
    const auto eval_all = [&] {
        return std::ranges::fold_left(std::views::zip(std::views::indices(items.size()), items), digest_seed, [&](std::uint64_t acc, auto entry) {
            const auto [index, item] = entry;
            const auto part = static_cast<std::uint32_t>(index);
            const auto now = since + std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>{item.elapsed});
            const double progress = look_with(Reader{list, evaluation, part}, part, rasm_rhino_style_state_hover, now).width;
            return progress > 0.0 && progress < 1.0 ? mix_f64(acc, progress) : 0U;
        });
    };
    const std::uint64_t expected_digest = eval_all();
    std::uint64_t last_digest{};
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            last_digest = eval_all();
            benchmark::DoNotOptimize(last_digest);
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state, expected_digest != 0U && expected_digest != digest_seed && last_digest == expected_digest, "Display look transition oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

auto display_list_dag_validate(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    constexpr std::uint32_t component_count = 64U;
    const std::vector<rasm_rhino_component> components(component_count);
    const std::vector<double> values(component_count, 1.0);
    std::array<rasm_rhino_format, 1> formats{};
    formats.front().factor = 1.0;
    formats.front().kind = rasm_rhino_format_kind_number;
    formats.front().angle = static_cast<rasm_rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees);
    constexpr std::array characters{
        std::uint16_t{'H'},
        std::uint16_t{'e'},
        std::uint16_t{'l'},
        std::uint16_t{'v'},
        std::uint16_t{'e'},
        std::uint16_t{'t'},
        std::uint16_t{'i'},
        std::uint16_t{'c'},
        std::uint16_t{'a'},
    };
    const std::array fonts{
        rasm_rhino_font{
            .family = {.first = 0U, .count = static_cast<std::uint32_t>(characters.size())},
            .weight = static_cast<rasm_rhino_font_weight>(ON_Font::Weight::Normal),
            .style = static_cast<rasm_rhino_font_style>(ON_Font::Style::Upright),
            .stretch = static_cast<rasm_rhino_font_stretch>(ON_Font::Stretch::Medium),
            .reserved = 0U,
        },
    };
    constexpr std::array<rasm_rhino_style, 1> styles{};
    std::vector<rasm_rhino_operation> operations;
    operations.reserve(static_cast<std::size_t>(count) * 3U);
    const auto parts = std::views::iota(0U, count)
                       | std::views::transform([&](std::uint32_t index) {
                             const auto first = static_cast<std::uint32_t>(operations.size());
                             if (index != 0U) {
                                 operations.append_range(std::array{
                                     rasm_rhino_operation{.constant = 0.0, .component = (index - 1U) / 2U, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U},
                                     rasm_rhino_operation{.constant = 0.0, .component = index % component_count, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
                                     rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U},
                                 });
                             } else {
                                 operations.push_back(rasm_rhino_operation{.constant = 1.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U});
                             }
                             rasm_rhino_part part{};
                             part.frame = {
                                 .origin = {},
                                 .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
                                 .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
                                 .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
                                 .equation = {0.0, 0.0, 1.0, 0.0},
                             };
                             part.origin.x.program = {.first = first, .count = static_cast<std::uint32_t>(operations.size()) - first};
                             part.shown.constant = 1.0;
                             part.repeat.constant = 1.0;
                             part.group = index;
                             part.frame_kind = rasm_rhino_frame_kind_model;
                             return part;
                         })
                       | std::ranges::to<std::vector>();
    rasm_rhino_display_list spec{};
    spec.scale = 1.0;
    const auto bind = [&spec](rasm_rhino_display_pool pool, const auto& items) { std::span{spec.pools}[static_cast<std::size_t>(pool)] = {.data = items.data(), .count = items.size()}; };
    bind(rasm_rhino_display_pool_parts, parts);
    bind(rasm_rhino_display_pool_components, components);
    bind(rasm_rhino_display_pool_values, values);
    bind(rasm_rhino_display_pool_operations, operations);
    bind(rasm_rhino_display_pool_formats, formats);
    bind(rasm_rhino_display_pool_styles, styles);
    bind(rasm_rhino_display_pool_fonts, fonts);
    bind(rasm_rhino_display_pool_characters, characters);
    const rasm::rhino::Pool<rasm::rhino::viewport::Image> images{3U};
    const auto run = [&] { return validate_list_rows(images, spec, std::nullopt).and_then(prepare_list_parts); };
    const auto valid = run();
    if (!valid || valid->order.size() != count || valid->stack != 2U) {
        state.SkipWithError("Production display list rejected the DAG fixture");
        return;
    }
    std::expected<Rows, Refusal> last{std::unexpected{Refusal::invalid}};
    {
        Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            {
                const rasm::bench::Scoped_measurement_pause pause{state, pmu};
                last = std::unexpected{Refusal::invalid};
            }
            last = run();
            benchmark::DoNotOptimize(last);
            benchmark::ClobberMemory();
        }
    }
    verify_oracle(state, last && last->order == valid->order && last->stack == 2U && last->facts.size() == count, "Production display list validation order mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 4>{
            benchmark::RegisterBenchmark("RhinoDisplay/BytecodeEvalArithmetic", bytecode_eval_bench<Program::arithmetic>)
                ->Arg(16)
                ->Arg(256)
                ->Arg(4096)
                ->Unit(benchmark::kNanosecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoDisplay/BytecodeEvalTrigAndPlaced", bytecode_eval_bench<Program::trig_placed>)
                ->Arg(16)
                ->Arg(256)
                ->Arg(4096)
                ->Unit(benchmark::kNanosecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoDisplay/StyledBezierTransition", bezier_transition_bench)->Arg(1000)->Arg(10000)->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoDisplay/DisplayListDagValidate", display_list_dag_validate)->Arg(50)->Arg(500)->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN),
        };
    });
}
