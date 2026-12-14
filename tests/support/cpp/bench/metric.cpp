#include "bench/metric.hpp"

#include <benchmark/benchmark_api.h>
#include <glaze/core/common.hpp>
#include <glaze/exceptions/json_exceptions.hpp>
#include <glaze/forward.hpp>

#include <format>
#include <map>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>

// --- [CODECS] --------------------------------------------------------------------------

template <>
struct glz::meta<rasm::bench::Budget> {
    using enum rasm::bench::Budget;
    static constexpr auto value = enumerate("latency", latency, "ceiling", ceiling, "zero-tolerance", zero_tolerance, "instructions", instructions);
};

template <>
struct glz::meta<rasm::bench::Polarity> {
    using enum rasm::bench::Polarity;
    static constexpr auto value = enumerate(lower, higher);
};

template <>
struct glz::meta<rasm::bench::Sampling> {
    using enum rasm::bench::Sampling;
    static constexpr auto value = enumerate(sampled, exact, context);
};

template <>
struct glz::meta<rasm::bench::Unit> {
    using enum rasm::bench::Unit;
    static constexpr auto value = enumerate("ns", nanoseconds, "nJ", nanojoules, "bytes", bytes, "MPix/s", megapixels_per_second);
};

template <>
struct glz::meta<rasm::bench::Metric> {
    static constexpr auto value = object(&rasm::bench::Metric::budget, &rasm::bench::Metric::polarity, &rasm::bench::Metric::sampling, &rasm::bench::Metric::unit);
};

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, std::span<const Metric> metrics) -> void {
    const auto named = metrics | std::views::transform([](const Metric& metric) static { return std::pair{metric.name, metric}; }) | std::ranges::to<std::map>();
    benchmark::AddCustomContext(std::format("metrics/{}", owner), glz::ex::write_json(named));
}

}
