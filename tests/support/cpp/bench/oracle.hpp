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

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto digest(std::span<const std::byte> bytes) noexcept -> std::uint64_t;

template <std::ranges::contiguous_range Range>
    requires std::ranges::sized_range<Range> && std::is_trivially_copyable_v<std::ranges::range_value_t<Range>> && (!std::same_as<std::ranges::range_value_t<Range>, std::byte>)
auto digest(const Range& values) noexcept -> std::uint64_t {
    return digest(std::as_bytes(std::span{values}));
}

inline auto record_digest(benchmark::State& state, std::uint64_t hash) -> void {
    state.counters["oracle"] = benchmark::Counter{static_cast<double>(hash & ((1ULL << 52U) - 1U)), benchmark::Counter::kAvgThreads};
}

auto verify_oracle(benchmark::State& state, bool holds, std::string_view message) -> void;

inline auto verify_oracle(benchmark::State& state, bool holds, std::uint64_t hash, std::string_view message) -> void {
    record_digest(state, hash);
    verify_oracle(state, holds, message);
}

template <std::equality_comparable Value>
    requires std::formattable<Value, char>
auto verify_oracle(benchmark::State& state, const Value& expected, const Value& actual) -> void {
    const auto text = std::format("{}", expected);
    verify_oracle(state, expected == actual, digest(text), expected == actual || state.skipped() ? std::string{} : std::format("expected {}, measured {}", text, actual));
}

template <typename Value>
    requires std::is_enum_v<Value> && (!std::formattable<Value, char>)
auto verify_oracle(benchmark::State& state, Value expected, Value actual) -> void {
    verify_oracle(state, std::to_underlying(expected), std::to_underlying(actual));
}

template <std::floating_point Value>
auto verify_oracle(benchmark::State& state, Value expected, Value actual, Value tolerance) -> void {
    const auto text = std::format("{}", expected);
    const bool holds = std::isfinite(expected) && std::isfinite(actual) && std::abs(actual - expected) <= tolerance;
    verify_oracle(state, holds, digest(text), holds || state.skipped() ? std::string{} : std::format("expected {} within {}, measured {}", text, tolerance, actual));
}

template <std::equality_comparable Value, std::formattable<char> Error>
    requires std::formattable<Value, char>
auto verify_oracle(benchmark::State& state, const Value& expected, const std::expected<Value, Error>& actual) -> void {
    actual ? verify_oracle(state, expected, *actual) : verify_oracle(state, false, std::format("expected {}, refused with {}", expected, actual.error()));
}

template <typename Value, std::formattable<char> Error>
    requires std::is_enum_v<Value> && (!std::formattable<Value, char>)
auto verify_oracle(benchmark::State& state, Value expected, const std::expected<Value, Error>& actual) -> void {
    verify_oracle(state, std::to_underlying(expected), actual.transform([](Value value) static noexcept { return std::to_underlying(value); }));
}

}
