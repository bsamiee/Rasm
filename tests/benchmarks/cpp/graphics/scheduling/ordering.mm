#include "graphics/scheduling/ordering.h"

#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <random>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hpp"
#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/status.h"
#include "metal/buffer.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Executor;
using graphics::scheduling::Failure;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pair {
    std::uint32_t key;
    std::uint32_t item;

    auto operator==(const Pair&) const -> bool = default;
};

struct Work {
    scheduling_planner planner;
    std::variant<scheduling_sum, scheduling_sort, scheduling_index> record;
    std::uint32_t given;
    std::uint32_t wanted;
    std::vector<std::uint32_t> input;
    std::vector<std::uint32_t> expected;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto drawn(std::size_t count, std::uint32_t most) -> std::vector<std::uint32_t> {
    std::mt19937 engine{static_cast<std::uint32_t>(count)};
    return std::views::repeat(0U, count) | std::views::transform([&](std::uint32_t) { return std::uniform_int_distribution<std::uint32_t>{0U, most}(engine); }) | std::ranges::to<std::vector>();
}

auto paired(std::span<const std::uint32_t> keys) -> std::vector<Pair> {
    return std::views::zip_transform([](std::uint32_t key, std::uint32_t at) static { return Pair{.key = key, .item = at}; }, keys, std::views::iota(0U)) | std::ranges::to<std::vector>();
}

auto words(std::span<const Pair> pairs) -> std::vector<std::uint32_t> {
    return pairs | std::views::transform([](const Pair& pair) static { return std::array{pair.key, pair.item}; }) | std::views::join | std::ranges::to<std::vector>();
}

auto summed(std::uint32_t count) -> Work {
    auto counts = drawn((count / 4UZ + 1UZ) * 4UZ, 15U);
    std::vector<std::uint32_t> sums(count + 1UZ);
    std::partial_sum(counts.begin(), counts.begin() + count, sums.begin() + 1);
    return {
        .planner = reinterpret_cast<scheduling_planner>(scheduling_sum_plan),
        .record = scheduling_sum{.capacity = count},
        .given = scheduling_sum_role_values,
        .wanted = scheduling_sum_role_sums,
        .input = std::move(counts),
        .expected = std::move(sums)
    };
}

auto compacted(std::uint32_t count) -> Work {
    auto flags = drawn((count / 4UZ + 1UZ) * 4UZ, 1U);
    auto places = std::views::indices(count) | std::views::filter([&](std::uint32_t at) { return flags[at] != 0U; }) | std::ranges::to<std::vector>();
    return {
        .planner = reinterpret_cast<scheduling_planner>(scheduling_sum_plan),
        .record = scheduling_sum{.capacity = count},
        .given = scheduling_sum_role_values,
        .wanted = scheduling_sum_role_places,
        .input = std::move(flags),
        .expected = std::move(places)
    };
}

auto sorted(std::uint32_t count, std::uint32_t bits) -> Work {
    auto pairs = paired(drawn(count, bits < 32U ? (1U << bits) - 1U : ~0U));
    auto input = words(pairs);
    std::ranges::stable_sort(pairs, {}, &Pair::key);
    return {
        .planner = reinterpret_cast<scheduling_planner>(scheduling_sort_plan),
        .record = scheduling_sort{.capacity = count, .first = 0U, .last = bits, .descending = 0U},
        .given = scheduling_sort_role_pairs,
        .wanted = scheduling_sort_role_sorted,
        .input = std::move(input),
        .expected = words(pairs)
    };
}

auto indexed(std::uint32_t count, std::uint32_t buckets) -> Work {
    auto pairs = paired(drawn(count, buckets));
    auto input = words(pairs);
    std::ranges::sort(pairs, {}, &Pair::key);
    const auto place = [&](std::uint32_t bucket) { return static_cast<std::uint32_t>(std::ranges::distance(pairs.begin(), std::ranges::lower_bound(pairs, bucket, {}, &Pair::key))); };
    return {
        .planner = reinterpret_cast<scheduling_planner>(scheduling_index_plan),
        .record = scheduling_index{.capacity = count, .buckets = buckets},
        .given = scheduling_index_role_pairs,
        .wanted = scheduling_index_role_starts,
        .input = std::move(input),
        .expected = std::views::indices(buckets + 1U) | std::views::transform(place) | std::ranges::to<std::vector>()
    };
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto message_of(const Failure& failure) -> std::string { return failure.message; }

auto opened(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const auto path = test::metal::companion_library().string();
    const scheduling_shaders shaders{.path = path.c_str(), .bytes = nullptr, .size = 0U};
    return Queue::open([device newMTL4CommandQueue], { .shaders = std::span{&shaders, 1U} });
}

auto ordered(benchmark::State& state, const std::function<Work(const benchmark::State&)>& stated) -> void {
    @autoreleasepool {
        const auto work = std::invoke(stated, std::as_const(state));
        const auto measured = test::metal::default_device().transform_error(described).and_then([&](id<MTLDevice> device) {
            return opened(device).transform_error(message_of).and_then([&](const std::shared_ptr<Queue>& queue) {
                const Executor executor{queue};
                const auto capacity = std::max(work.input.size(), work.expected.size()) * sizeof(std::uint32_t);
                const id<MTLBuffer> result = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
                std::vector<Bound> bound(std::max(work.given, work.wanted) + 1U);
                bound[work.given].resource = [device newBufferWithBytes:work.input.data() length:work.input.size() * sizeof(std::uint32_t) options:MTLResourceStorageModeShared];
                bound[work.wanted].resource = result;
                const Operation operation{
                    .planner = work.planner,
                    .record = work.record.visit([](const auto& record) static -> const void* { return &record; }),
                    .request = {.held = 1ULL << work.given, .wanted = 1ULL << work.wanted},
                    .resources = bound
                };
                auto submit = [&] {
                    const double before = queue->usage().seconds;
                    return executor.run(std::span{&operation, 1U}).transform_error(message_of).transform([&, before] { return queue->usage().seconds - before; });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); }).transform([&] {
                    state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(queue->usage().peak)};
                    return std::ranges::equal(test::metal::buffer_span<const std::uint32_t>(result).first(work.expected.size()), work.expected);
                });
            });
        });
        record_digest(state, digest(work.expected));
        verify(state, measured.value_or(false), measured.error_or("The GPU gave another order or sum than the processor"));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    describe("scheduling", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    constexpr std::array<std::int64_t, 3> counts{1 << 14, 1 << 18, 1 << 22};
    const auto count_of = [](const benchmark::State& state) static { return static_cast<std::uint32_t>(state.range(0)); };
    const auto second_of = [](const benchmark::State& state) static { return static_cast<std::uint32_t>(state.range(1)); };
    const auto add = [&](const std::string& name, const std::vector<std::vector<std::int64_t>>& ranges, const std::vector<std::string>& names, std::function<Work(const benchmark::State&)> stated) {
        benchmark::RegisterBenchmark(name, ordered, std::move(stated))->ArgsProduct(ranges)->ArgNames(names)->UseManualTime()->Unit(benchmark::kMicrosecond);
    };
    const std::vector<std::int64_t> sizes{std::from_range, counts};
    add("scheduling/sum", {sizes}, {"count"}, [=](const benchmark::State& state) { return summed(count_of(state)); });
    add("scheduling/compaction", {sizes}, {"count"}, [=](const benchmark::State& state) { return compacted(count_of(state)); });
    add("scheduling/sort", {sizes, {16, 32}}, {"count", "bits"}, [=](const benchmark::State& state) { return sorted(count_of(state), second_of(state)); });
    add("scheduling/index", {sizes, {1 << 10, 1 << 20}}, {"count", "buckets"}, [=](const benchmark::State& state) { return indexed(count_of(state), second_of(state)); });
}

}
