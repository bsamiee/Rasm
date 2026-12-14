#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "data/handles/pool.hpp"

namespace rasm::bench::handles {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Order : std::uint8_t {
    sequential,
    shuffled,
    zipf,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t handles_seed = 0xB004'2026U;
inline constexpr std::uint32_t pool_serial = 1U;
inline constexpr std::size_t fixed_count = std::size_t{1U} << 15U;

// --- [MODELS] --------------------------------------------------------------------------

struct Pooled {
    std::unique_ptr<data::handles::Pool<std::uint64_t>> pool;
    std::vector<data::handles::Handle> handles;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto payload_of(std::size_t index) noexcept -> std::uint64_t { return (std::uint64_t{index} * 31U) + 7U; }

constexpr auto payload_total(std::size_t count) noexcept -> std::uint64_t { return (31U * (std::uint64_t{count} * (count - 1U) / 2U)) + (7U * std::uint64_t{count}); }

constexpr auto payload_sum(std::span<const std::size_t> indices) noexcept -> std::uint64_t {
    return std::ranges::fold_left(indices | std::views::transform(payload_of), std::uint64_t{0U}, std::plus{});
}

inline auto lcg_of(std::size_t count) noexcept -> Deterministic_lcg { return Deterministic_lcg{handles_seed ^ static_cast<std::uint32_t>(count)}; }

inline auto add_payload(data::handles::Pool<std::uint64_t>& pool, std::size_t index) {
    return pool.add([index](data::handles::Handle) noexcept { return payload_of(index); });
}

inline auto pool_of(std::size_t count) -> Pooled {
    auto pool = std::make_unique<data::handles::Pool<std::uint64_t>>(pool_serial);
    auto handles =
        std::views::indices(count) | std::views::transform([&pool](std::size_t index) { return add_payload(*pool, index).value_or(data::handles::Handle{}); }) | std::ranges::to<std::vector>();
    return Pooled{.pool = std::move(pool), .handles = std::move(handles)};
}

inline auto zipf_indices(std::size_t count, Deterministic_lcg& lcg) -> std::vector<std::size_t> {
    const auto ranked = shuffled_indices(count, lcg);
    auto cumulative = std::views::indices(count) | std::views::transform([](std::size_t rank) { return 1.0 / static_cast<double>(rank + 1U); }) | std::ranges::to<std::vector>();
    std::inclusive_scan(cumulative.begin(), cumulative.end(), cumulative.begin());
    return std::views::indices(count) | std::views::transform([&](auto) {
        const auto rank = std::ranges::distance(cumulative.begin(), std::ranges::upper_bound(cumulative, lcg.next_unit() * cumulative.back()));
        return ranked[std::ranges::min(static_cast<std::size_t>(rank), count - 1U)];
    }) | std::ranges::to<std::vector>();
}

inline constexpr std::array<std::vector<std::size_t> (*)(std::size_t), 3> access_orders{
    [](std::size_t count) { return std::views::indices(count) | std::ranges::to<std::vector>(); },
    [](std::size_t count) {
        auto lcg = lcg_of(count);
        return shuffled_indices(count, lcg);
    },
    [](std::size_t count) {
        auto lcg = lcg_of(count);
        return zipf_indices(count, lcg);
    },
};

inline auto handles_at(std::span<const data::handles::Handle> issued, std::span<const std::size_t> order) -> std::vector<data::handles::Handle> {
    return order | std::views::transform([issued](std::size_t index) { return issued[index]; }) | std::ranges::to<std::vector>();
}

inline auto sum_found(const data::handles::Pool<std::uint64_t>& pool, std::span<const data::handles::Handle> handles) noexcept -> std::uint64_t {
    return std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t sum, data::handles::Handle handle) noexcept {
        return sum + pool.find(handle).transform([](std::reference_wrapper<const std::uint64_t> held) noexcept { return held.get(); }).value_or(0U);
    });
}

auto find(benchmark::State& state, Order order_kind) -> void;

auto find_stale(benchmark::State& state) -> void;

auto find_cold(benchmark::State& state) -> void;

auto add_remove(benchmark::State& state, Order order_kind) -> void;

auto register_batch(benchmark::State& state, bool rollback) -> void;

auto foreign(benchmark::State& state) -> void;

auto entries(benchmark::State& state) -> void;

}
