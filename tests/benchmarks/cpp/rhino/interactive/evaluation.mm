#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <functional>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::bench::interactive {

namespace {

using rhino::scene::Clock;
using rhino::scene::Evaluation;
using rhino::scene::List;
using rhino::scene::Reader;
using rhino::scene::Value;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto frame_period = std::chrono::microseconds{16'667};
constexpr rasm_rhino_transition eased{.seconds = 1.0e6, .x1 = 0.25, .y1 = 0.1, .x2 = 0.25, .y2 = 1.0};

// --- [MODELS] --------------------------------------------------------------------------

struct Program_row {
    auto (*origin)(std::uint32_t part, std::uint32_t first, std::uint32_t second) -> std::vector<rasm_rhino_operation>;
    auto (*expected)(const Reader& reader) -> double;
    rasm_rhino_frame_kind odd_frame;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr std::array program_rows{
    Program_row{
        .origin = [](std::uint32_t part, std::uint32_t first, std::uint32_t second) static {
            return std::vector{
                operation(rasm_rhino_operation_kind_component, first),
                operation(rasm_rhino_operation_kind_initial, second),
                operation(rasm_rhino_operation_kind_add),
                constant(0.75 + (0.01 * static_cast<double>(part % 19U))),
                operation(rasm_rhino_operation_kind_multiply),
                operation(rasm_rhino_operation_kind_requested, first),
                operation(rasm_rhino_operation_kind_minimum),
            };
        },
        .expected = [](const Reader& at) static {
            const auto program = rhino::scene::slice(at.rows().operations, at.row().origin.x.program);
            const Value& first = at.list().values[program[0].component];
            const Value& second = at.list().values[program[1].component];
            return std::fmin((first.current + second.initial) * program[3].constant, first.requested);
        },
        .odd_frame = rasm_rhino_frame_kind_model,
    },
    Program_row{
        .origin = [](std::uint32_t part, std::uint32_t first, std::uint32_t second) static {
            return part == 0U ? std::vector{constant(1.0)}
                              : std::vector{
                                    operation(rasm_rhino_operation_kind_placed, parent_of(part), part % 3U),
                                    operation(rasm_rhino_operation_kind_component, first),
                                    operation(rasm_rhino_operation_kind_cosine),
                                    operation(rasm_rhino_operation_kind_requested, second),
                                    operation(rasm_rhino_operation_kind_initial, first),
                                    operation(rasm_rhino_operation_kind_sine),
                                    operation(rasm_rhino_operation_kind_arctangent),
                                    constant(2.0),
                                    operation(rasm_rhino_operation_kind_component, second),
                                    operation(rasm_rhino_operation_kind_logarithm),
                                    operation(rasm_rhino_operation_kind_add),
                                };
        },
        .expected = [](const Reader& at) static {
            const auto program = rhino::scene::slice(at.rows().operations, at.row().origin.x.program);
            const auto trig = [&] {
                const Evaluation& evaluation = at.evaluation();
                const std::uint32_t parent = program[0].component;
                const Value& first = at.list().values[program[1].component];
                const Value& second = at.list().values[program[3].component];
                const ON_3dPoint origin = evaluation.placements[parent].origin;
                const bool crosses = at.row().frame_kind == rasm_rhino_frame_kind_screen && at.rows().parts[parent].frame_kind != rasm_rhino_frame_kind_screen;
                const ON_3dPoint placed = at.placement().inverse * (crosses ? evaluation.cell_inverses[at.part()] * (evaluation.screen * origin) : origin);
                const double across = std::array{placed.x, placed.y, placed.z}[program[0].axis] * std::cos(first.current);
                return std::atan2(across, second.requested * std::sin(first.initial)) + (std::numbers::ln2 / std::log(second.current));
            };
            return program.size() == 1U ? program[0].constant : trig();
        },
        .odd_frame = rasm_rhino_frame_kind_screen,
    },
};

auto placed_within(const Display_list& fixture, std::span<const double> targets, const Evaluation& evaluation) -> bool {
    const auto& placements = evaluation.placements;
    const auto bounds = [&](std::uint32_t part) {
        const std::uint32_t component = fixture.operations[fixture.parts[part].origin.x.program.first + 1U].component;
        const auto [low, high] = std::minmax(fixture.values[component], targets[component]);
        return std::pair{placements[part].origin.x - placements[parent_of(part)].origin.x, std::pair{low, high}};
    };
    return std::ranges::all_of(std::views::iota(0U, static_cast<std::uint32_t>(fixture.parts.size())), [&](std::uint32_t part) {
        const auto [step, range] = part == 0U ? std::pair{placements[0].origin.x, std::pair{1.0, 1.0}} : bounds(part);
        const ON_3dPoint& at = placements[part].origin;
        const rasm_rhino_place& origin = fixture.parts[part].origin;
        return step >= range.first - 1.0e-9 && step <= range.second + 1.0e-9 && std::fabs(at.y - origin.y.constant) <= 1.0e-9 && std::fabs(at.z - origin.z.constant) <= 1.0e-9;
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Program Kind>
[[gnu::noinline, gnu::aligned(128)]] auto evaluate(benchmark::State& state) -> void {
    constexpr const Program_row& row = program_rows[std::to_underlying(Kind)];
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    Display_list fixture = display_list_of(count, list_components, lcg, row.origin, sector_of);
    std::ranges::for_each(fixture.parts | std::views::drop(1) | std::views::stride(2), [](rasm_rhino_part& part) { part.frame_kind = program_rows[std::to_underlying(Kind)].odd_frame; });
    const auto list = list_of(fixture);
    verify_oracle(state, list.has_value(), "validate_list_rows refused the program fixture");
    std::ranges::for_each(list ? std::optional{*list} : std::nullopt, [&](const std::shared_ptr<List>& held) {
        Evaluation& evaluation = rhino::scene::prepare(*held, frame_view(), Clock::time_point{});
        const auto readers = rhino::scene::indices_of(held->rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{*held, evaluation, part}; });
        const double expected_sum = std::ranges::fold_left(readers | std::views::transform(row.expected), 0.0, std::plus{});
        const double last = measure(state, [&] {
            ++evaluation.revision;
            return std::ranges::fold_left(readers, 0.0, [](double sum, const Reader& reader) noexcept { return sum + rhino::scene::evaluate(reader, reader.row().origin.x); });
        });
        verify_oracle(state, std::fabs(last - expected_sum) <= 1.0e-11 * std::ranges::max(1.0, std::fabs(expected_sum)), "scene::evaluate sum differs from its reference");
        state.SetItemsProcessed(state.iterations() * count);
        state.SetComplexityN(state.range(0));
    });
}

template <Motion Kind>
[[gnu::noinline, gnu::aligned(128)]] auto prepare(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const Display_list fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    const auto targets = Kind == Motion::animating ? fixture.values | std::views::transform([&lcg](double) { return 2.0 + (lcg.next_unit() * 6.0); }) | std::ranges::to<std::vector>() : fixture.values;
    const auto list = list_of(fixture);
    verify_oracle(state, list.has_value(), "validate_list_rows refused the display list fixture");
    std::ranges::for_each(list ? std::optional{*list} : std::nullopt, [&](const std::shared_ptr<List>& held) {
        const rhino::scene::View view = frame_view();
        Clock::time_point now = Clock::time_point{} + std::chrono::seconds{1};
        const bool eased_in = rhino::scene::ease(*held, 0U, targets, eased, now).has_value();
        const Evaluation& warmed = rhino::scene::prepare(*held, view, now);
        const std::uint64_t first_revision = warmed.revision;
        const std::uint64_t last_revision = measure(state, [&] {
            now += Kind == Motion::animating ? frame_period : Clock::duration::zero();
            return rhino::scene::prepare(*held, view, now).revision;
        });
        const auto rebuilt = Kind == Motion::animating ? static_cast<std::uint64_t>(state.iterations()) : std::uint64_t{0};
        verify_oracle(state, eased_in && last_revision == first_revision + rebuilt && placed_within(fixture, targets, warmed), "scene::prepare rebuilt a settled frame, kept an animating one, or misplaced a part");
        state.SetItemsProcessed(state.iterations() * count);
        state.SetComplexityN(state.range(0));
    });
}

template auto evaluate<Program::arithmetic>(benchmark::State& state) -> void;
template auto evaluate<Program::trig_placed>(benchmark::State& state) -> void;
template auto prepare<Motion::settled>(benchmark::State& state) -> void;
template auto prepare<Motion::animating>(benchmark::State& state) -> void;

}
