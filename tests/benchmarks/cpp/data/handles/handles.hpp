#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "data/handles/slot_map.hpp"

namespace bench::handles {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t handles_seed = 0xB004'2026U;
inline constexpr std::uint32_t pool_serial = 1U;
inline constexpr std::size_t fixed_count = std::size_t{1U} << 15U;

// --- [MODELS] --------------------------------------------------------------------------

struct Pooled {
    std::unique_ptr<data::handles::Slot_map<std::uint64_t>> pool;
    std::vector<data::handles::Handle<>> handles;
};

struct Churn {
    Pooled pooled;
    std::vector<std::size_t> churned;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto payload_of(std::size_t index) noexcept -> std::uint64_t { return (std::uint64_t{index} * 31U) + 7U; }

constexpr auto payload_total(std::size_t count) noexcept -> std::uint64_t { return (31U * (std::uint64_t{count} * (count - 1U) / 2U)) + (7U * std::uint64_t{count}); }

constexpr auto payload_sum(std::span<const std::size_t> indices) noexcept -> std::uint64_t {
    return std::ranges::fold_left(indices | std::views::transform(payload_of), std::uint64_t{0U}, std::plus{});
}

inline auto sequential(std::size_t count) -> std::vector<std::size_t> { return std::views::indices(count) | std::ranges::to<std::vector>(); }

inline auto shuffled(std::size_t count) -> std::vector<std::size_t> {
    Deterministic_lcg lcg{handles_seed ^ static_cast<std::uint32_t>(count)};
    auto indices = sequential(count);
    shuffle(indices, lcg);
    return indices;
}

inline auto add_payload(data::handles::Slot_map<std::uint64_t>& pool, std::size_t index) {
    return pool.add([index](data::handles::Handle<>) noexcept { return payload_of(index); });
}

template <std::invocable<std::size_t> Order>
auto pool_of(std::size_t count, Order order) -> Pooled {
    auto pool = std::make_unique<data::handles::Slot_map<std::uint64_t>>(pool_serial);
    const auto issued =
        std::views::indices(count) | std::views::transform([&pool](std::size_t index) { return add_payload(*pool, index).value_or(data::handles::Handle<>{}); }) | std::ranges::to<std::vector>();
    return Pooled{.pool = std::move(pool), .handles = std::invoke(order, count) | std::views::transform([&issued](std::size_t index) { return issued[index]; }) | std::ranges::to<std::vector>()};
}

template <std::invocable<std::size_t> Order>
auto churn_of(std::size_t count, Order order) -> Churn {
    return Churn{.pooled = pool_of(count, sequential), .churned = std::invoke(order, count) | std::views::take(count / 2U) | std::ranges::to<std::vector>()};
}

inline auto sum_found(const data::handles::Slot_map<std::uint64_t>& pool, std::span<const data::handles::Handle<>> handles) noexcept -> std::uint64_t {
    return std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t sum, data::handles::Handle<> handle) noexcept {
        return sum + pool.find(handle).transform([](std::reference_wrapper<const std::uint64_t> held) static noexcept { return held.get(); }).value_or(0U);
    });
}

auto added(std::size_t count) -> std::uint64_t;

auto churn(Churn& fixture) -> std::uint64_t;

auto find_cold(benchmark::State& state) -> void;

auto entries(benchmark::State& state) -> void;

}
