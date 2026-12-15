#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <string>

#include "bench/deterministic_lcg.hpp"
#include "cases.hpp"
#include "metal/buffer.hpp"

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Copy;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t mebibyte = 1UZ << 20U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto words_of(const Compute_harness& harness, std::size_t bytes, std::uint32_t frame) -> std::expected<id<MTLBuffer>, Compute_error> {
    return harness.buffer(NSUInteger{bytes}).transform([frame](id<MTLBuffer> _Nonnull buffer) {
        Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U)};
        std::ranges::generate(test::metal::buffer_span<std::uint64_t>(buffer), [&lcg] { return lcg.next_u64(); });
        return buffer;
    });
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto copy(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const auto bytes = static_cast<std::size_t>(state.range(0)) * mebibyte;
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(harness.buffer(NSUInteger{bytes}), words_of(harness, bytes, 0U), words_of(harness, bytes, 1U)).transform([&](const auto& held) {
            const auto& [destination, first, second] = held;
            return Gpu_workload{
                .frames = {{Copy{.source = first, .destination = destination}}, {Copy{.source = second, .destination = destination}}},
                .output = destination,
                .bytes = bytes * 2U,
                .complexity = bytes,
            };
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_device(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    benchmark::RegisterBenchmark("imaging/copy", copy, context)->ArgName("mebibytes")->Arg(16)->Arg(256)->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

}
