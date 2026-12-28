#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>

#include "data/outcomes/traversal.hpp"
#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto least_normal = double{std::numeric_limits<float>::min()};
inline constexpr auto greatest_finite = double{std::numeric_limits<float>::max()};
inline constexpr auto unlimited = std::numeric_limits<double>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

struct Control_name {
    const char* text;

    template <typename Words>
        requires std::is_array_v<Words>
    consteval Control_name(const Words& words)
        : text{std::data(words)} {}
};

struct Limit {
    const char* control;
    std::size_t offset;
    std::size_t stride;
    std::uint32_t count;
    double (*number)(std::span<const std::byte> place);
    double least;
    double most;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto kept_within(const scheduling_refusal& stated) -> std::expected<void, scheduling_refusal> {
    return stated.value >= stated.least && stated.value <= stated.most ? std::expected<void, scheduling_refusal>{} : std::unexpected{stated};
}

auto within(Control_name control, auto value, auto least, auto most, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return kept_within({.control = control.text, .value = static_cast<double>(value), .least = static_cast<double>(least), .most = static_cast<double>(most), .row = row, .reserved = 0U});
}

auto every(const std::same_as<std::expected<void, scheduling_refusal>> auto&... checks) -> std::expected<void, scheduling_refusal> {
    const std::array outcomes{checks...};
    const auto refused = std::ranges::find_if_not(outcomes, [](const auto& outcome) static { return outcome.has_value(); });
    return refused != outcomes.end() ? *refused : std::expected<void, scheduling_refusal>{};
}

template <std::ranges::input_range Rows, typename Check>
auto each_row(Rows&& rows, Check check) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(
        std::views::zip(std::views::iota(1U), std::forward<Rows>(rows)), [&check](const auto& numbered) { return std::invoke(check, std::get<1>(numbered), std::get<0>(numbered)); });
}

// --- [STATED_IN_HEADERS]

template <typename Number>
constexpr auto limit(const char* control, std::size_t offset, std::uint32_t count, auto least, auto most) -> Limit {
    constexpr auto number = [](std::span<const std::byte> place) static {
        Number held{};
        std::ranges::copy(place.first(sizeof(held)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
        return static_cast<double>(held);
    };
    return {.control = control, .offset = offset, .stride = sizeof(Number), .count = count, .number = number, .least = static_cast<double>(least), .most = static_cast<double>(most)};
}

template <typename Record>
auto limits_of() -> std::span<const Limit>;

template <auto List>
auto limits_in() -> std::span<const Limit>;

template <std::ranges::input_range Limits>
auto kept_within(std::span<const std::byte> record, Limits&& limits, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(std::forward<Limits>(limits), [&](const Limit& limit) {
        return data::outcomes::each(std::views::indices(limit.count), [&](std::uint32_t index) {
            return kept_within(
                {.control = limit.control, .value = limit.number(record.subspan(limit.offset + index * limit.stride)), .least = limit.least, .most = limit.most, .row = row, .reserved = 0U});
        });
    });
}

template <typename Record, typename... Parts>
auto among(const Record& record, const Parts&... parts) {
    return [first = std::as_bytes(std::span{&record, 1UZ}).data(), ... held = std::as_bytes(std::span{&parts, 1UZ})](const Limit& limit) {
        const auto holds = [&](std::span<const std::byte> part) {
            const auto start = static_cast<std::size_t>(std::ranges::distance(first, part.data()));
            return limit.offset >= start && limit.offset < start + part.size();
        };
        return (holds(held) || ...);
    };
}

template <typename Record>
auto within_limits(const Record& record) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&record, 1UZ}), limits_of<Record>());
}

template <typename Record, typename... Parts>
    requires(sizeof...(Parts) > 0U)
auto within_limits(const Record& record, const Parts&... parts) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&record, 1UZ}), limits_of<Record>() | std::views::filter(among(record, parts...)));
}

template <typename Record, typename... Parts>
auto within_limits_besides(const Record& record, const Parts&... parts) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&record, 1UZ}), limits_of<Record>() | std::views::filter(std::not_fn(among(record, parts...))));
}

template <auto List, typename Entry>
auto entry_within_limits(const Entry& entry, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&entry, 1UZ}), limits_in<List>(), row);
}

template <auto List, std::ranges::input_range Rows>
auto rows_within_limits(Rows&& rows) -> std::expected<void, scheduling_refusal> {
    return each_row(std::forward<Rows>(rows), entry_within_limits<List, std::ranges::range_value_t<Rows>>);
}

}

#pragma clang assume_nonnull end
