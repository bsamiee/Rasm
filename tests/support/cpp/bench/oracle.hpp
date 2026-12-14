#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <xxhash.h>

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::contiguous_range Range>
    requires std::ranges::sized_range<Range> && std::is_trivially_copyable_v<std::ranges::range_value_t<Range>>
auto digest(const Range& values) noexcept -> std::uint64_t {
    const auto bytes = std::as_bytes(std::span{values});
    return XXH3_64bits(bytes.data(), bytes.size());
}

inline auto verify_oracle(benchmark::State& state, bool holds, std::string_view message) -> void {
    const auto failure = holds ? std::nullopt : std::make_optional<std::string>(message);
    std::ranges::for_each(failure, [&state](const std::string& reason) { state.SkipWithError(reason); });
}

template <std::formattable<char> Value>
auto stated(const Value& value) -> std::string {
    return std::format("{}", value);
}

template <typename Value>
    requires std::is_enum_v<Value> && (!std::formattable<Value, char>)
auto stated(Value value) -> std::string {
    return stated(std::to_underlying(value));
}

inline auto record_expected(benchmark::State& state, std::string_view expected) -> void {
    constexpr std::uint64_t exact_in_a_double = (1ULL << 52U) - 1U;
    state.counters["oracle"] = benchmark::Counter{static_cast<double>(digest(expected) & exact_in_a_double), benchmark::Counter::kAvgThreads};
}

template <std::equality_comparable Value>
    requires requires(const Value& value) { stated(value); }
auto verify_oracle(benchmark::State& state, const Value& expected, const Value& actual) -> void {
    record_expected(state, stated(expected));
    verify_oracle(state, expected == actual, std::format("expected {}, measured {}", stated(expected), stated(actual)));
}

template <std::floating_point Value>
auto verify_oracle(benchmark::State& state, Value expected, Value actual, Value tolerance) -> void {
    record_expected(state, stated(expected));
    verify_oracle(state, std::abs(actual - expected) <= tolerance, std::format("expected {} within {}, measured {}", expected, tolerance, actual));
}

template <typename Value, std::formattable<char> Error>
auto verify_oracle(benchmark::State& state, const Value& expected, const std::expected<Value, Error>& actual) -> void {
    actual ? verify_oracle(state, expected, *actual) : verify_oracle(state, false, std::format("expected {}, refused with {}", stated(expected), actual.error()));
}

}
