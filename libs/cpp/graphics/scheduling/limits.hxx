#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/limits.hxx"

#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto least_normal = double{std::numeric_limits<float>::min()};
inline constexpr auto greatest_finite = double{std::numeric_limits<float>::max()};

// --- [TYPES] ---------------------------------------------------------------------------

struct Control_name {
    const char* text;

    template <typename Words>
        requires std::is_array_v<Words>
    explicit(false) consteval Control_name(const Words& words)
        : text{std::data(words)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto kept_within(const scheduling_refusal& stated) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::require(stated.value >= stated.least && stated.value <= stated.most, stated);
}

auto within(Control_name control, auto value, auto least, auto most, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return kept_within({.control = control.text, .value = static_cast<double>(value), .least = static_cast<double>(least), .most = static_cast<double>(most), .row = row, .reserved = 0U});
}

inline auto counted(Control_name control, std::uint32_t count, bool present, double most) -> std::expected<void, scheduling_refusal> { return within(control, count, 0.0, present ? most : 0.0); }

auto every(const std::same_as<std::expected<void, scheduling_refusal>> auto&... checks) -> std::expected<void, scheduling_refusal> { return data::outcomes::all<scheduling_refusal>(checks...); }

template <std::ranges::input_range Rows, typename Check>
auto each_row(Rows&& rows, Check check) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(std::views::zip(std::views::iota(1U), std::forward<Rows>(rows)), [&check](const auto& numbered) {
        const auto& [row, entry] = numbered;
        return std::invoke(check, entry, row).transform_error([row](scheduling_refusal refusal) {
            refusal.row = refusal.row == 0U && refusal.control != nullptr ? row : refusal.row;
            return refusal;
        });
    });
}

inline auto lamp_direction(const shading_light& lamp, std::uint32_t row, Control_name control = "lamps.center") -> std::expected<void, scheduling_refusal> {
    const auto& way = lamp.center;
    return lamp.shape == shading_light_shape_distant ? within(control, std::hypot(way.x, way.y, way.z), least_normal, greatest_finite, row) : std::expected<void, scheduling_refusal>{};
}

template <typename Scene, typename Projection = std::identity>
    requires std::convertible_to<std::invoke_result_t<Projection, decltype(*std::declval<const Scene&>().lamps)>, shading_light>
auto direct_lamps(Control_name control, const Scene& scene, std::uint32_t count, std::uint32_t most, Projection project = {}) -> std::expected<void, scheduling_refusal> {
    return counted(control, count, scene.lamps != nullptr, most).and_then([&] {
        return each_row(data::outcomes::borrowed(scene.lamps, count) | std::views::transform(project), [](const shading_light& lamp, std::uint32_t row) static {
            return every(lamp_direction(lamp, row),
                within("lamps.emitter", lamp.emitter, 0U, 0U, row),
                within("lamps.mask_count", lamp.mask_count, lamp.masks != 0U ? 1U : 0U, lamp.masks != 0U ? std::uint32_t{shading_light_most_masks} : 0U, row));
        });
    });
}

inline auto finite(Control_name control, std::span<const float> values, std::size_t width) -> std::expected<void, scheduling_refusal> {
    const auto wrong = std::ranges::find_if_not(values, [](float value) static { return std::isfinite(value); });
    const auto row = width != 0U ? static_cast<std::uint32_t>(static_cast<std::size_t>(wrong - values.begin()) / width) + 1U : 0U;
    return wrong == values.end() ? std::expected<void, scheduling_refusal>{} : within(control, *wrong, -greatest_finite, greatest_finite, row);
}

inline auto finite(Control_name control, float value) -> std::expected<void, scheduling_refusal> { return within(control, value, -greatest_finite, greatest_finite); }

template <typename Record>
auto finite(Control_name control, const Record& record) -> std::expected<void, scheduling_refusal> {
    return finite(control, std::bit_cast<std::array<float, sizeof(Record) / sizeof(float)>>(record), 0U);
}

template <std::ranges::input_range Limits>
auto kept_within(std::span<const std::byte> record, Limits&& limits, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(std::forward<Limits>(limits), [&](const graphics::shading::Limit& limit) {
        return data::outcomes::each(std::views::indices(limit.count), [&](std::uint32_t index) {
            return kept_within(
                {.control = limit.control, .value = limit.number(record.subspan(limit.offset + index * limit.stride)), .least = limit.least, .most = limit.most, .row = row, .reserved = 0U});
        });
    });
}

template <typename Record, typename... Members>
auto among(const Record& record, const Members&... members) {
    return [first = std::as_bytes(std::span{&record, 1UZ}).data(), ... held = std::as_bytes(std::span{&members, 1UZ})](const graphics::shading::Limit& limit) {
        const auto holds = [&](std::span<const std::byte> member) {
            const auto start = static_cast<std::size_t>(std::ranges::distance(first, member.data()));
            return limit.offset >= start && limit.offset < start + member.size();
        };
        return sizeof...(Members) == 0U || (holds(held) || ...);
    };
}

template <typename Record, typename... Members>
auto within_limits(const Record& record, const Members&... members) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&record, 1UZ}), graphics::shading::limits_of<Record>() | std::views::filter(among(record, members...)));
}

template <auto List, typename Entry, typename... Members>
auto entry_within_limits(const Entry& entry, std::uint32_t row, const Members&... members) -> std::expected<void, scheduling_refusal> {
    return kept_within(std::as_bytes(std::span{&entry, 1UZ}), graphics::shading::limits_in<List>() | std::views::filter(among(entry, members...)), row);
}

}

#pragma clang assume_nonnull end
