#pragma once

#include <algorithm>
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

#include "data/outcomes/requirements.hpp"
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
    explicit(false) consteval Control_name(const Words& words)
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
    return data::outcomes::require(stated.value >= stated.least && stated.value <= stated.most, stated);
}

auto within(Control_name control, auto value, auto least, auto most, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return kept_within({.control = control.text, .value = static_cast<double>(value), .least = static_cast<double>(least), .most = static_cast<double>(most), .row = row, .reserved = 0U});
}

auto every(const std::same_as<std::expected<void, scheduling_refusal>> auto&... checks) -> std::expected<void, scheduling_refusal> { return data::outcomes::all<scheduling_refusal>(checks...); }

template <std::ranges::input_range Rows, typename Check>
auto each_row(Rows&& rows, Check check) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(
        std::views::zip(std::views::iota(1U), std::forward<Rows>(rows)), [&check](const auto& numbered) { return std::invoke(check, std::get<1>(numbered), std::get<0>(numbered)); });
}

// --- [STATED_IN_HEADERS]

template <typename Number>
constexpr auto limit(Control_name control, std::size_t offset, std::uint32_t count, auto least, auto most) -> Limit {
    constexpr auto number = [](std::span<const std::byte> place) static {
        Number held{};
        std::ranges::copy(place.first(sizeof(held)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
        return static_cast<double>(held);
    };
    return {.control = control.text, .offset = offset, .stride = sizeof(Number), .count = count, .number = number, .least = static_cast<double>(least), .most = static_cast<double>(most)};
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

template <typename Record, typename... Members>
auto among(const Record& record, const Members&... members) {
    return [first = std::as_bytes(std::span{&record, 1UZ}).data(), ... held = std::as_bytes(std::span{&members, 1UZ})](const Limit& limit) {
        const auto holds = [&](std::span<const std::byte> member) {
            const auto start = static_cast<std::size_t>(std::ranges::distance(first, member.data()));
            return limit.offset >= start && limit.offset < start + member.size();
        };
        return sizeof...(Members) == 0U || (holds(held) || ...);
    };
}

template <typename Record, typename... Members>
auto within_limits(const Record& record, const Members&... members) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&record, 1UZ}), limits_of<Record>() | std::views::filter(among(record, members...)));
}

template <auto List, typename Entry, typename... Members>
auto entry_within_limits(const Entry& entry, std::uint32_t row, const Members&... members) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&entry, 1UZ}), limits_in<List>() | std::views::filter(among(entry, members...)), row);
}

}

#pragma clang assume_nonnull end
