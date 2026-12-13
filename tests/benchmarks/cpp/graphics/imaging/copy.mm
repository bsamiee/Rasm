#include <benchmark/state.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "cases.hpp"

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Copy;
using test::metal::Step;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t mebibyte = std::size_t{1U} << 20U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto words_of(const Compute_harness& harness, std::size_t bytes, std::uint32_t frame) -> std::expected<id<MTLBuffer>, Compute_error> {
    return harness.buffer(NSUInteger{bytes}).transform([frame](id<MTLBuffer> _Nonnull buffer) {
        Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U)};
        std::ranges::generate(test::metal::buffer_span<std::uint64_t>(buffer), [&lcg] { return lcg.next_u64(); });
        return buffer;
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::noinline, gnu::aligned(128)]] auto copy(benchmark::State& state) -> void {
    const auto bytes = static_cast<std::size_t>(state.range(0)) * mebibyte;
    run_case(state, [&](const Compute_harness& harness) {
        return joined(harness.buffer(NSUInteger{bytes}), words_of(harness, bytes, 0U), words_of(harness, bytes, 1U)).transform([&](const auto& held) {
            const auto& [destination, first, second] = held;
            return Workload{
                .frames = {std::vector<Step>{Copy{.source = first, .destination = destination}}, std::vector<Step>{Copy{.source = second, .destination = destination}}},
                .output = destination,
                .bytes = bytes * 2U,
                .complexity = bytes,
            };
        });
    });
}

}
