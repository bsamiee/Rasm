#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <opennurbs.h>
#include <opennurbs_evaluate_nurbs.h>
#include <opennurbs_math.h>
#include <opennurbs_point.h>
#include <opennurbs_xform.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"
#include "rhino/display/lists.h"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace {

using rasm::bench::Deterministic_lcg;
using rasm::bench::digest_seed;
using rasm::bench::mix_f64;
using rasm::bench::mix_u64;
using rasm::bench::Pmu_scope;
using rasm::bench::verify_oracle;
using rasm::rhino::Refusal;
using rasm::rhino::unreachable_enumerator;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Operand_kind : std::uint8_t {
    leaf,
    component,
    placed,
    state,
    binary,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t display_eval_seed = 0xD15E'2026U;
constexpr std::uint32_t coord_axes = 3U;

// --- [MODELS] --------------------------------------------------------------------------

struct Eval_value {
    double current{};
    double initial{};
    double requested{};
};

struct Eval_placement {
    ON_Xform inverse{ON_Xform::IdentityTransformation};
    ON_3dPoint origin{};
    double state{};
};

struct Eval_context {
    std::vector<rasm_rhino_operation> operations{};
    std::vector<rasm_rhino_scalar> scalars{};
    std::vector<Eval_value> values{};
    std::vector<Eval_placement> placements{};
    std::vector<ON_Xform> cell_inverses{};
    std::vector<rasm_rhino_frame_kind> part_frames{};
    std::vector<double> stack{};
    ON_Xform screen{ON_Xform::IdentityTransformation};
    double point_size{4.0};
    std::uint32_t modifiers{0U};
    std::uint32_t active_part{0U};
};

struct Stack_state {
    std::size_t current{0U};
    std::size_t deepest{0U};
};

struct Dag_fixture {
    std::vector<rasm_rhino_component> components{};
    std::vector<rasm_rhino_operation> operations{};
    std::vector<rasm_rhino_part> parts{};
    std::vector<std::uint32_t> dep_offsets{};
    std::vector<std::uint32_t> dep_targets{};
};

struct Dag_summary {
    std::size_t max_stack_depth{0U};
    std::uint64_t order_digest{digest_seed};
    std::uint32_t validated_parts{0U};
    std::uint32_t reserved{0U};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto equal_tol(double left, double right) noexcept [[clang::nonallocating]] -> bool {
    const double gap = std::fabs(left - right);
    return gap <= ON_ZERO_TOLERANCE || gap <= (std::fabs(left) + std::fabs(right)) * ON_RELATIVE_TOLERANCE;
}

auto transform_point(const ON_Xform& xform, std::array<double, 3> point) noexcept [[clang::nonallocating]] -> std::array<double, 3> {
    const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(xform.m_xform);
    const auto row = [&rows, point](std::size_t index) noexcept {
        const std::array<double, 4>& entries = rows[index];
        return (entries[0] * point[0]) + (entries[1] * point[1]) + (entries[2] * point[2]) + entries[3];
    };
    const double weight = row(3U);
    return {row(0U) / weight, row(1U) / weight, row(2U) / weight};
}

auto run_program(const Eval_context& ctx, rasm_rhino_range program, std::span<double> stack) noexcept [[clang::nonallocating]] -> double {
    const std::span<const rasm_rhino_operation> ops = std::span{ctx.operations}.subspan(program.first, program.count);
    const std::size_t depth = std::ranges::fold_left(ops, std::size_t{0U}, [&ctx, stack](std::size_t top, const rasm_rhino_operation& op) noexcept {
        const auto push = [stack, top](double value) noexcept {
            stack[top] = value;
            return top + 1U;
        };
        const auto fold = [stack, top](auto combine) noexcept {
            stack[top - 2U] = combine(stack[top - 2U], stack[top - 1U]);
            return top - 1U;
        };
        switch (op.kind) {
        case rasm_rhino_operation_kind_constant:
            return push(op.constant);
        case rasm_rhino_operation_kind_component:
            return push(ctx.values[op.component].current);
        case rasm_rhino_operation_kind_initial:
            return push(ctx.values[op.component].initial);
        case rasm_rhino_operation_kind_requested:
            return push(ctx.values[op.component].requested);
        case rasm_rhino_operation_kind_placed: {
            const auto pt = std::bit_cast<std::array<double, 3>>(ctx.placements[op.component].origin);
            const bool crosses = ctx.part_frames[ctx.active_part] == rasm_rhino_frame_kind_screen && ctx.part_frames[op.component] != rasm_rhino_frame_kind_screen;
            return push(transform_point(ctx.placements[ctx.active_part].inverse, crosses ? transform_point(ctx.cell_inverses[ctx.active_part], transform_point(ctx.screen, pt)) : pt)[op.axis]);
        }
        case rasm_rhino_operation_kind_state:
            return push(ctx.placements[op.component].state);
        case rasm_rhino_operation_kind_modifier:
            return push(op.component != 0U && (ctx.modifiers & op.component) == op.component ? 1.0 : 0.0);
        case rasm_rhino_operation_kind_point_size:
            return push(ctx.point_size);
        case rasm_rhino_operation_kind_add:
            return fold([](double left, double right) static noexcept { return left + right; });
        case rasm_rhino_operation_kind_subtract:
            return fold([](double left, double right) static noexcept { return left - right; });
        case rasm_rhino_operation_kind_multiply:
            return fold([](double left, double right) static noexcept { return left * right; });
        case rasm_rhino_operation_kind_divide:
            return fold([](double left, double right) static noexcept { return left / right; });
        case rasm_rhino_operation_kind_power:
            return fold([](double left, double right) static noexcept { return std::pow(left, right); });
        case rasm_rhino_operation_kind_logarithm:
            return fold([](double left, double right) static noexcept { return std::log(left) / std::log(right); });
        case rasm_rhino_operation_kind_minimum:
            return fold([](double left, double right) static noexcept { return std::fmin(left, right); });
        case rasm_rhino_operation_kind_maximum:
            return fold([](double left, double right) static noexcept { return std::fmax(left, right); });
        case rasm_rhino_operation_kind_less:
            return fold([](double left, double right) static noexcept { return left < right ? 1.0 : 0.0; });
        case rasm_rhino_operation_kind_equal:
            return fold([](double left, double right) static noexcept { return equal_tol(left, right) ? 1.0 : 0.0; });
        case rasm_rhino_operation_kind_cosine:
            return fold([](double left, double right) static noexcept { return left * std::cos(right); });
        case rasm_rhino_operation_kind_sine:
            return fold([](double left, double right) static noexcept { return left * std::sin(right); });
        case rasm_rhino_operation_kind_arctangent:
            return fold([](double left, double right) static noexcept { return std::atan2(left, right); });
        }
        unreachable_enumerator();
    });
    return stack[depth - 1U];
}

auto evaluate_scalar(const Eval_context& ctx, const rasm_rhino_scalar& scalar, std::span<double> stack) noexcept [[clang::nonallocating]] -> double {
    return scalar.program.count == 0U ? scalar.constant : run_program(ctx, scalar.program, stack);
}

auto bezier_progress(const rasm_rhino_transition& transition, double elapsed) noexcept -> std::optional<double> {
    if (transition.seconds <= 0.0 || elapsed < 0.0 || elapsed >= transition.seconds) {
        return std::nullopt;
    }
    const double time = elapsed / transition.seconds;
    std::array<double, 3> roots{};
    const int count =
        ON_SolveCubicEquation(1.0 + (3.0 * transition.x1) - (3.0 * transition.x2), (3.0 * transition.x2) - (6.0 * transition.x1), 3.0 * transition.x1, -time, roots.data(), &roots[1], &roots[2]);
    const std::span<const double> real = std::span{roots}.first(static_cast<std::size_t>(std::ranges::max(count, 0)));
    const auto inside = std::ranges::find_if(real, [](double root) static noexcept { return root >= 0.0 && root <= 1.0; });
    const std::array<double, 4> heights{0.0, transition.y1, transition.y2, 1.0};
    double height = time;
    ON_EvaluateBezier(1, false, 4, 1, heights.data(), 0.0, 1.0, 0, inside == real.end() ? time : *inside, 1, &height);
    return height;
}

auto make_eval_context(std::size_t expr_count, bool hard_trig_placed) -> Eval_context {
    Deterministic_lcg lcg{display_eval_seed ^ (hard_trig_placed ? 0x7216'0000U : 0xA217'0000U) ^ static_cast<std::uint32_t>(expr_count)};
    Eval_context ctx{};
    constexpr std::size_t comp_count = 64U;
    constexpr std::size_t part_count = 32U;
    ctx.values = std::views::indices(comp_count)
                 | std::views::transform([&lcg](std::size_t) noexcept {
                       return Eval_value{
                           .current = 1.5 + (lcg.next_unit() * 6.0),
                           .initial = 1.2 + (lcg.next_unit() * 4.0),
                           .requested = 2.0 + (lcg.next_unit() * 5.0),
                       };
                   })
                 | std::ranges::to<std::vector>();
    ctx.placements = std::views::indices(part_count)
                     | std::views::transform([&lcg](std::size_t index) {
                           const double angle = static_cast<double>(index) * 0.21;
                           const ON_Xform xf = ON_Xform::TranslationTransformation(lcg.next_signed_unit() * 4.0, lcg.next_signed_unit() * 4.0, lcg.next_signed_unit() * 2.0)
                                               * ON_Xform::RotationTransformationFromAngleRadians(angle, ON_3dVector::ZAxis, ON_3dPoint::Origin);
                           return Eval_placement{
                               .inverse = xf.Inverse(),
                               .origin = ON_3dPoint{lcg.next_signed_unit() * 10.0, lcg.next_signed_unit() * 10.0, lcg.next_signed_unit() * 5.0},
                               .state = static_cast<double>(index % 4U),
                           };
                       })
                     | std::ranges::to<std::vector>();
    ctx.cell_inverses.assign(part_count, ON_Xform::DiagonalTransformation(0.5, 0.5, 1.0));
    ctx.part_frames = std::views::indices(part_count)
                      | std::views::transform([](std::size_t index) static noexcept { return index == 0U ? rasm_rhino_frame_kind_screen : rasm_rhino_frame_kind_model; })
                      | std::ranges::to<std::vector>();
    ctx.screen = ON_Xform::TranslationTransformation(960.0, 540.0, 0.0) * ON_Xform::DiagonalTransformation(48.0, -48.0, 1.0);
    ctx.stack.assign(16U, 0.0);
    ctx.scalars.reserve(expr_count);
    for (const std::size_t index : std::views::indices(expr_count)) {
        const auto c0 = static_cast<std::uint32_t>(index % comp_count);
        const auto c1 = static_cast<std::uint32_t>(((index * 7U) + 3U) % comp_count);
        const auto p0 = static_cast<std::uint32_t>(1U + (index % (part_count - 1U)));
        const auto first = static_cast<std::uint32_t>(ctx.operations.size());
        if (!hard_trig_placed) {
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c1, .axis = 0U, .kind = rasm_rhino_operation_kind_initial, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U});
            ctx.operations.push_back(
                rasm_rhino_operation{.constant = 0.75 + (0.01 * static_cast<double>(index % 19U)), .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_multiply, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_requested, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_minimum, .reserved = 0U});
        } else {
            ctx.operations.push_back(
                rasm_rhino_operation{.constant = 0.0, .component = p0, .axis = static_cast<std::uint32_t>(index % coord_axes), .kind = rasm_rhino_operation_kind_placed, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_cosine, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c1, .axis = 0U, .kind = rasm_rhino_operation_kind_requested, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c0, .axis = 0U, .kind = rasm_rhino_operation_kind_initial, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_sine, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_arctangent, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 2.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = c1, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_logarithm, .reserved = 0U});
            ctx.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U});
        }
        const auto count = static_cast<std::uint32_t>(ctx.operations.size() - first);
        ctx.scalars.push_back(rasm_rhino_scalar{.constant = 0.0, .program = rasm_rhino_range{.first = first, .count = count}});
    }
    return ctx;
}

auto reference_eval_sum(const Eval_context& ctx, bool hard_trig_placed) noexcept -> double {
    const std::size_t comp_count = ctx.values.size();
    const std::size_t part_count = ctx.placements.size();
    return std::ranges::fold_left(std::views::indices(ctx.scalars.size()), 0.0, [&](double acc, std::size_t index) noexcept {
        const std::size_t c0 = index % comp_count;
        const std::size_t c1 = ((index * 7U) + 3U) % comp_count;
        if (!hard_trig_placed) {
            const double val = std::fmin((ctx.values[c0].current + ctx.values[c1].initial) * (0.75 + (0.01 * static_cast<double>(index % 19U))), ctx.values[c0].requested);
            return acc + val;
        }
        const std::size_t p0 = 1U + (index % (part_count - 1U));
        const auto pt = std::bit_cast<std::array<double, 3>>(ctx.placements[p0].origin);
        const std::array<double, 3> placed = transform_point(ctx.placements[0].inverse, transform_point(ctx.cell_inverses[0], transform_point(ctx.screen, pt)));
        const double lhs = placed[index % coord_axes] * std::cos(ctx.values[c0].current);
        const double rhs = ctx.values[c1].requested * std::sin(ctx.values[c0].initial);
        const double val = std::atan2(lhs, rhs) + (std::numbers::ln2 / std::log(ctx.values[c1].current));
        return acc + val;
    });
}

auto bytecode_eval_bench(benchmark::State& state, bool hard_trig_placed) -> void {
    const auto expr_count = static_cast<std::size_t>(state.range(0));
    Eval_context ctx = make_eval_context(expr_count, hard_trig_placed);
    const std::span<double> stack{ctx.stack};
    const double expected_sum = reference_eval_sum(ctx, hard_trig_placed);
    double last_sum = 0.0;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            double total = std::ranges::fold_left(ctx.scalars, 0.0, [&ctx, stack](double acc, const rasm_rhino_scalar& scalar) noexcept { return acc + evaluate_scalar(ctx, scalar, stack); });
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

auto bytecode_eval_arithmetic(benchmark::State& state) -> void { bytecode_eval_bench(state, false); }

auto bytecode_eval_trig_placed(benchmark::State& state) -> void { bytecode_eval_bench(state, true); }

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
    const auto eval_all = [&items] noexcept {
        return std::ranges::fold_left(items, digest_seed, [](std::uint64_t acc, const Active_transition& item) noexcept {
            const std::optional<double> height = bezier_progress(item.curve, item.elapsed);
            return height && *height >= -1.0e-6 && *height <= 1.0 + 1.0e-6 ? mix_f64(acc, *height) : 0U;
        });
    };
    const std::uint64_t expected_digest = eval_all();
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = eval_all();
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, expected_digest != 0U && last_digest == expected_digest, "Bezier transition progress oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

constexpr auto operand_of(rasm_rhino_operation_kind kind) noexcept -> std::optional<Operand_kind> {
    switch (kind) {
    case rasm_rhino_operation_kind_constant:
    case rasm_rhino_operation_kind_modifier:
    case rasm_rhino_operation_kind_point_size:
        return Operand_kind::leaf;
    case rasm_rhino_operation_kind_component:
    case rasm_rhino_operation_kind_initial:
    case rasm_rhino_operation_kind_requested:
        return Operand_kind::component;
    case rasm_rhino_operation_kind_placed:
        return Operand_kind::placed;
    case rasm_rhino_operation_kind_state:
        return Operand_kind::state;
    case rasm_rhino_operation_kind_add:
    case rasm_rhino_operation_kind_subtract:
    case rasm_rhino_operation_kind_multiply:
    case rasm_rhino_operation_kind_divide:
    case rasm_rhino_operation_kind_power:
    case rasm_rhino_operation_kind_logarithm:
    case rasm_rhino_operation_kind_minimum:
    case rasm_rhino_operation_kind_maximum:
    case rasm_rhino_operation_kind_less:
    case rasm_rhino_operation_kind_equal:
    case rasm_rhino_operation_kind_cosine:
    case rasm_rhino_operation_kind_sine:
    case rasm_rhino_operation_kind_arctangent:
        return Operand_kind::binary;
    }
    return std::nullopt;
}

auto validate_program_depth(const Dag_fixture& dag, rasm_rhino_range range) noexcept -> std::expected<std::size_t, Refusal> {
    if (range.first > dag.operations.size() || range.count > dag.operations.size() - range.first) {
        return std::unexpected{Refusal::out_of_range};
    }
    const std::span<const rasm_rhino_operation> ops = std::span{dag.operations}.subspan(range.first, range.count);
    const std::expected<Stack_state, Refusal> folded =
        std::ranges::fold_left(ops, std::expected<Stack_state, Refusal>{Stack_state{}}, [&dag](std::expected<Stack_state, Refusal> acc, const rasm_rhino_operation& op) noexcept {
            return acc.and_then([&dag, &op](Stack_state held) noexcept -> std::expected<Stack_state, Refusal> {
                const std::optional<Operand_kind> operand = operand_of(op.kind);
                if (!operand) {
                    return std::unexpected{Refusal::invalid};
                }
                const bool valid_ref = *operand == Operand_kind::leaf || *operand == Operand_kind::binary || (*operand == Operand_kind::component && op.component < dag.components.size())
                                       || (*operand == Operand_kind::placed && op.axis < coord_axes && op.component < dag.parts.size())
                                       || (*operand == Operand_kind::state && op.component < dag.parts.size());
                if (!valid_ref) {
                    return std::unexpected{Refusal::out_of_range};
                }
                if (*operand == Operand_kind::binary) {
                    return held.current >= 2U ? std::expected<Stack_state, Refusal>{Stack_state{.current = held.current - 1U, .deepest = held.deepest}} : std::unexpected{Refusal::invalid};
                }
                return Stack_state{.current = held.current + 1U, .deepest = std::ranges::max(held.deepest, held.current + 1U)};
            });
        });
    return folded.and_then([range](Stack_state state) noexcept -> std::expected<std::size_t, Refusal> {
        return state.current == std::ranges::min(std::size_t{range.count}, std::size_t{1U}) ? std::expected<std::size_t, Refusal>{state.deepest} : std::unexpected{Refusal::invalid};
    });
}

auto validate_dag(const Dag_fixture& dag, std::span<std::uint32_t> indegree, std::span<std::uint32_t> queue) -> std::expected<Dag_summary, Refusal> {
    const std::size_t part_count = dag.parts.size();
    std::ranges::fill(indegree, 0U);
    std::size_t max_depth = 0U;
    for (const std::size_t part_idx : std::views::indices(part_count)) {
        const rasm_rhino_part& part = dag.parts[part_idx];
        if (!magic_enum::enum_contains(part.frame_kind) || !magic_enum::enum_flags_contains(part.flags) || part.group >= part_count) {
            return std::unexpected{Refusal::invalid};
        }
        const std::array<rasm_rhino_scalar, 6> scalars{part.origin.x, part.origin.y, part.origin.z, part.shown, part.repeat, part.repeat_rotation};
        for (const rasm_rhino_scalar& scalar : scalars) {
            const std::expected<std::size_t, Refusal> depth = validate_program_depth(dag, scalar.program);
            if (!depth) {
                return std::unexpected{depth.error()};
            }
            max_depth = std::ranges::max(max_depth, *depth);
        }
        const std::uint32_t start = dag.dep_offsets[part_idx];
        const std::uint32_t end = dag.dep_offsets[part_idx + 1U];
        for (const std::uint32_t edge : std::views::iota(start, end)) {
            const std::uint32_t target = dag.dep_targets[edge];
            if (target >= part_count) {
                return std::unexpected{Refusal::out_of_range};
            }
            indegree[target] += 1U;
        }
    }
    std::size_t head = 0U;
    std::size_t tail = 0U;
    for (const std::size_t part_idx : std::views::indices(part_count)) {
        if (indegree[part_idx] == 0U) {
            queue[tail] = static_cast<std::uint32_t>(part_idx);
            tail += 1U;
        }
    }
    while (head < tail) {
        const std::uint32_t node = queue[head];
        head += 1U;
        const std::uint32_t start = dag.dep_offsets[node];
        const std::uint32_t end = dag.dep_offsets[node + 1U];
        for (const std::uint32_t edge : std::views::iota(start, end)) {
            const std::uint32_t target = dag.dep_targets[edge];
            indegree[target] -= 1U;
            if (indegree[target] == 0U) {
                queue[tail] = target;
                tail += 1U;
            }
        }
    }
    if (tail != part_count) {
        return std::unexpected{Refusal::invalid};
    }
    const std::uint64_t order_digest = std::ranges::fold_left(queue.first(tail), digest_seed, [](std::uint64_t acc, std::uint32_t node) static noexcept { return mix_u64(acc, node); });
    return Dag_summary{
        .max_stack_depth = max_depth,
        .order_digest = order_digest,
        .validated_parts = static_cast<std::uint32_t>(part_count),
    };
}

auto make_dag_fixture(std::size_t part_count) -> Dag_fixture {
    Deterministic_lcg lcg{display_eval_seed ^ 0xDA60'0000U ^ static_cast<std::uint32_t>(part_count)};
    Dag_fixture dag{};
    dag.components.resize(64U);
    dag.parts.reserve(part_count);
    dag.dep_offsets.reserve(part_count + 1U);
    dag.dep_offsets.push_back(0U);
    for (const std::size_t idx : std::views::indices(part_count)) {
        const auto first_op = static_cast<std::uint32_t>(dag.operations.size());
        const auto dep_part = idx > 0U ? static_cast<std::uint32_t>(idx - 1U - (lcg.next_index(std::ranges::min(idx, std::size_t{8U})))) : 0U;
        if (idx > 0U) {
            dag.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = dep_part, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U});
            dag.operations.push_back(
                rasm_rhino_operation{.constant = 0.0, .component = static_cast<std::uint32_t>(idx % dag.components.size()), .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U});
            dag.operations.push_back(rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U});
        } else {
            dag.operations.push_back(rasm_rhino_operation{.constant = 1.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U});
        }
        const rasm_rhino_range prog{.first = first_op, .count = static_cast<std::uint32_t>(dag.operations.size() - first_op)};
        rasm_rhino_part part{};
        part.origin.x = rasm_rhino_scalar{.constant = 0.0, .program = prog};
        part.shown = rasm_rhino_scalar{.constant = 1.0, .program = {}};
        part.repeat = rasm_rhino_scalar{.constant = 1.0, .program = {}};
        part.group = static_cast<std::uint32_t>(idx);
        part.frame_kind = (idx % 5U == 0U) ? rasm_rhino_frame_kind_screen : rasm_rhino_frame_kind_model;
        part.flags = rasm_rhino_part_flags_none;
        dag.parts.push_back(part);
        const std::size_t out_degree = idx + 1U < part_count ? std::ranges::min(std::size_t{3U}, part_count - 1U - idx) : 0U;
        for (const std::size_t step : std::views::indices(out_degree)) {
            dag.dep_targets.push_back(static_cast<std::uint32_t>(idx + 1U + step));
        }
        dag.dep_offsets.push_back(static_cast<std::uint32_t>(dag.dep_targets.size()));
    }
    return dag;
}

auto display_list_dag_validate(benchmark::State& state) -> void {
    const auto part_count = static_cast<std::size_t>(state.range(0));
    const Dag_fixture dag = make_dag_fixture(part_count);
    std::vector<std::uint32_t> indegree(part_count, 0U);
    std::vector<std::uint32_t> queue(part_count, 0U);
    const std::expected<Dag_summary, Refusal> expected = validate_dag(dag, indegree, queue);
    verify_oracle(state, expected.has_value() && expected->validated_parts == part_count && expected->max_stack_depth == 2U, "Display list DAG fixture invalid");
    Dag_summary last{};
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::expected<Dag_summary, Refusal> summary = validate_dag(dag, indegree, queue);
            benchmark::DoNotOptimize(summary);
            benchmark::ClobberMemory();
            if (summary) {
                last = *summary;
            }
        }
    }
    verify_oracle(state, expected.has_value() && last.order_digest == expected->order_digest && last.validated_parts == expected->validated_parts, "Display list DAG validation oracle mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(part_count));
    state.SetComplexityN(state.range(0));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 4>{
            benchmark::RegisterBenchmark("RhinoDisplay/BytecodeEvalArithmetic", bytecode_eval_arithmetic)->Arg(16)->Arg(256)->Arg(4096)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoDisplay/BytecodeEvalTrigAndPlaced", bytecode_eval_trig_placed)->Arg(16)->Arg(256)->Arg(4096)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoDisplay/BezierTransitionProgress", bezier_transition_bench)->Arg(1000)->Arg(10000)->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("RhinoDisplay/DisplayListDagValidate", display_list_dag_validate)->Arg(50)->Arg(500)->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN),
        };
    });
}
