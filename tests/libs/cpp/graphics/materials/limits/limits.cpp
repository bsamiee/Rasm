#include "limits.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "subject.hpp"

namespace limits {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Visitor>
auto typed(const Scalar scalar, const Visitor visitor) {
    switch (scalar) {
    case Scalar::float32:
        return visitor(float{});
    case Scalar::uint32:
        return visitor(std::uint32_t{});
    case Scalar::int32:
        return visitor(std::int32_t{});
    case Scalar::uint16:
        return visitor(std::uint16_t{});
    case Scalar::uint8:
        return visitor(std::uint8_t{});
    }
    std::unreachable();
}

auto stored(std::vector<std::byte> record, const Control& control, const std::ranges::view auto lanes) -> std::vector<std::byte> {
    return typed(control.scalar, [&]<typename T>(T) {
        const auto bytes = lanes | std::views::transform([](const double value) static { return std::bit_cast<std::array<std::byte, sizeof(T)>>(static_cast<T>(value)); });
        std::ranges::copy(bytes | std::views::join, std::span{record}.subspan(control.offset).begin());
        return std::move(record);
    });
}

auto beside(const Control& control, const float) -> std::vector<double> {
    const auto next = [](const double at, const float toward) static { return static_cast<double>(std::nextafter(static_cast<float>(at), toward)); };
    return {next(control.least, -HUGE_VALF), next(control.most, HUGE_VALF), -control.most, 0.0, static_cast<double>(std::numeric_limits<float>::denorm_min()), -HUGE_VAL, HUGE_VAL, std::nan("")};
}

auto beside(const Control& control, const std::integral auto) -> std::vector<double> { return {control.least - 1.0, control.most + 1.0, 0.0, static_cast<double>(std::bit_cast<std::uint32_t>(0.6F))}; }

}

// --- [VALUES]

auto within(const Control& control) -> std::vector<double> { return {control.least, control.most}; }

auto outside(const Control& control) -> std::vector<double> {
    return typed(control.scalar, [&]<typename T>(const T scalar) {
        constexpr auto lowest = static_cast<double>(std::numeric_limits<T>::lowest());
        constexpr auto highest = static_cast<double>(std::numeric_limits<T>::max());
        return std::views::join(std::array{std::vector{lowest, highest}, beside(control, scalar)})
               | std::views::filter([&](const double value) { return !(value >= control.least && value <= control.most) && (std::floating_point<T> || (value >= lowest && value <= highest)); })
               | std::ranges::to<std::vector>();
    });
}

auto recorded(const Subject& subject, const Preset& preset) -> std::vector<std::byte> {
    return std::ranges::fold_left(subject.controls, std::pair{std::vector<std::byte>(subject.size), preset.values}, [](auto held, const Control& control) static {
        auto& [record, rest] = held;
        return std::pair{stored(std::move(record), control, rest.first(control.lanes)), rest.subspan(control.lanes)};
    }).first;
}

auto with(std::vector<std::byte> record, const Control& control, const double value) -> std::vector<std::byte> { return stored(std::move(record), control, std::views::repeat(value, control.lanes)); }

auto shifted(const std::vector<std::byte>& record, const std::size_t bytes) -> std::vector<std::byte> {
    std::vector<std::byte> moved(record.size());
    std::ranges::copy(record | std::views::take(record.size() - bytes), moved.begin() + static_cast<std::ptrdiff_t>(bytes));
    return moved;
}

// --- [REFUSALS]

namespace {

auto part_of(const std::string_view path) -> std::string_view { return path.substr(0U, path.ends_with(']') ? path.size() : path.rfind('.') + 1U); }

auto empty(const std::vector<std::byte>& record, const Control& control) -> bool {
    return std::ranges::all_of(
        std::span{record}.subspan(control.offset, control.lanes * typed(control.scalar, []<typename T>(T) { return sizeof(T); })), [](const std::byte held) static { return held == std::byte{}; });
}

auto held_within(const std::vector<std::byte>& record, const Control& control) -> bool {
    return typed(control.scalar, [&]<typename T>(T) {
        return std::ranges::all_of(std::views::indices(control.lanes), [&](const std::size_t lane) {
            T value{};
            std::ranges::copy(std::span{record}.subspan(control.offset + lane * sizeof(T), sizeof(T)), std::as_writable_bytes(std::span{&value, 1U}).begin());
            return static_cast<float>(value) >= static_cast<float>(control.least) && static_cast<float>(value) <= static_cast<float>(control.most);
        });
    });
}

}

auto Standing::refuses(const Control& control, const double value) const -> bool {
    return std::is_neq(value <=> 0.0) && std::ranges::any_of(unstated, [&](const std::string_view path) { return path != control.path && control.path.starts_with(part_of(path)); });
}

auto standing(const Subject& subject, const std::vector<std::byte>& record) -> Standing {
    const auto stated = [&](const Control& control) {
        const auto part = part_of(control.path);
        return part.empty() || std::ranges::any_of(subject.controls, [&](const Control& other) { return other.path.starts_with(part) && !empty(record, other); });
    };
    const auto outside = [&](const bool wanted) {
        return subject.controls
               | std::views::filter([&, wanted](const Control& control) { return !held_within(record, control) && stated(control) == wanted; })
               | std::views::transform(&Control::path)
               | std::ranges::to<std::vector>();
    };
    return {.broken = outside(true), .unstated = outside(false)};
}

auto listed(const Subject& subject, const std::vector<std::byte>& record, const Control& control) -> bool {
    const auto entry = [](const std::string_view path, const std::string_view list) static {
        const auto digits = path.substr(list.size());
        return std::ranges::fold_left(digits | std::views::take_while([](const char digit) static { return digit != ']'; }), 0UZ, [](const std::size_t sum, const char digit) static {
            return sum * 10U + static_cast<std::size_t>(digit - '0');
        });
    };
    return std::ranges::all_of(
        std::views::indices(control.path.size()) | std::views::filter([&](const std::size_t at) { return control.path.substr(at).starts_with("]."); }), [&](const std::size_t closing) {
            const auto list = control.path.substr(0U, control.path.rfind('[', closing) + 1U);
            return std::ranges::any_of(
                subject.controls, [&](const Control& other) { return other.path.starts_with(list) && entry(other.path, list) >= entry(control.path, list) && !empty(record, other); });
        });
}

// --- [VERDICTS]

auto Outlier::excess() const -> double { return std::isfinite(value) ? std::max(least - value, value - most) : HUGE_VAL; }

auto outliers(const std::span<const float> lanes, const std::span<const Property> properties) -> std::vector<Outlier> {
    constexpr double half_step = 0x1p-11;
    return properties | std::views::transform([&](const Property& property) {
        const auto held = lanes.subspan(property.first, property.lanes) | std::views::transform([&](const float value) {
            return Outlier{.property = std::string{property.name}, .value = static_cast<double>(value), .least = property.least, .most = property.most};
        });
        return std::ranges::max(held, {}, &Outlier::excess);
    }) | std::views::filter([](const Outlier& worst) static {
        return worst.excess() > half_step * std::max(std::abs(worst.least), std::abs(worst.most));
    }) | std::ranges::to<std::vector>();
}

}
