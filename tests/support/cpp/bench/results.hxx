#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<std::string_view> defects{};
    std::vector<Call_site> sites{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIGESTS]

auto digest(std::span<const std::byte> bytes) noexcept -> std::uint64_t;

template <std::ranges::contiguous_range Range>
    requires std::ranges::sized_range<Range> && std::is_trivially_copyable_v<std::ranges::range_value_t<Range>> && (!std::same_as<std::ranges::range_value_t<Range>, std::byte>)
auto digest(const Range& values) noexcept -> std::uint64_t {
    return digest(std::as_bytes(std::span{values}));
}

inline auto record_digest(benchmark::State& state, std::uint64_t hash) -> void {
    state.counters["digest"] = benchmark::Counter{static_cast<double>(hash & ((1ULL << 52U) - 1U)), benchmark::Counter::kAvgThreads};
}

// --- [VERIFICATION]

auto verify(benchmark::State& state, bool holds, std::string_view failure) -> void;

template <std::formattable<char> Value>
auto verify(benchmark::State& state, const Value& expected, const Value& actual) -> void {
    record_digest(state, digest(std::format("{}", expected)));
    verify(state, expected == actual, std::format("expected {}, measured {}", expected, actual));
}

template <typename Value>
    requires std::is_enum_v<Value>
auto verify(benchmark::State& state, Value expected, Value actual) -> void {
    verify(state, std::to_underlying(expected), std::to_underlying(actual));
}

template <std::floating_point Value>
auto verify(benchmark::State& state, Value expected, Value actual, Value tolerance) -> void {
    record_digest(state, digest(std::format("{}", expected)));
    verify(state, std::isfinite(expected) && std::abs(actual - expected) <= tolerance, std::format("expected {} within {}, measured {}", expected, tolerance, actual));
}

template <std::formattable<char> Value, std::formattable<char> Error>
auto verify(benchmark::State& state, const Value& expected, const std::expected<Value, Error>& actual) -> void {
    actual ? verify(state, expected, *actual) : verify(state, false, std::format("expected {}, refused with {}", expected, actual.error()));
}

}
