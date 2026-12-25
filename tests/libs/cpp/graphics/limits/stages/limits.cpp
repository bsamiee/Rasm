#include "limits.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <format>
#include <limits>
#include <ranges>
#include <utility>

namespace limits {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Visitor>
auto typed(const Scalar scalar, const Visitor visitor) {
    switch (scalar) {
    case Scalar::float32: return visitor(float{});
    case Scalar::uint32: return visitor(std::uint32_t{});
    case Scalar::int32: return visitor(std::int32_t{});
    case Scalar::uint16: return visitor(std::uint16_t{});
    case Scalar::uint8: return visitor(std::uint8_t{});
    }
    std::unreachable();
}

auto stored(std::vector<std::byte> record, const Control& control, const std::ranges::view auto lanes) -> std::vector<std::byte> {
    typed(control.scalar, [&]<typename T>(T) {
        const auto bytes = lanes | std::views::transform([](const double value) static { return std::bit_cast<std::array<std::byte, sizeof(T)>>(static_cast<T>(value)); });
        std::ranges::copy(bytes | std::views::join, std::span{record}.subspan(control.offset).begin());
        return 0;
    });
    return record;
}

}

// --- [VALUES]

auto within(const Control& control) -> std::vector<double> { return {control.least, control.most}; }

auto outside(const Control& control) -> std::vector<double> {
    return typed(control.scalar, [&]<typename T>(T) {
        using Limits = std::numeric_limits<T>;
        const std::array ends{static_cast<double>(Limits::lowest()), static_cast<double>(Limits::max())};
        const auto near = [&] {
            if constexpr (std::floating_point<T>) {
                const auto next = [](const double at, const float toward) { return static_cast<double>(std::nextafter(static_cast<float>(at), toward)); };
                return std::vector{next(control.least, -HUGE_VALF), next(control.most, HUGE_VALF), -control.most, 0.0, static_cast<double>(Limits::denorm_min()), -HUGE_VAL, HUGE_VAL, std::nan("")};
            } else {
                return std::vector{control.least - 1.0, control.most + 1.0, 0.0, static_cast<double>(std::bit_cast<std::uint32_t>(0.6F))};
            }
        }();
        return std::views::join(std::array{std::vector(ends.begin(), ends.end()), near})
             | std::views::filter([&](const double value) { return !(value >= control.least && value <= control.most) && (std::floating_point<T> || (value >= ends[0] && value <= ends[1])); })
             | std::ranges::to<std::vector>();
    });
}

auto recorded(const Subject& subject, const Preset& preset) -> std::vector<std::byte> {
    auto rest = preset.values;
    return std::ranges::fold_left(subject.controls, std::vector<std::byte>(subject.size), [&](std::vector<std::byte> held, const Control& control) {
        const auto lanes = rest.first(control.lanes);
        rest = rest.subspan(control.lanes);
        return stored(std::move(held), control, lanes);
    });
}

auto with(std::vector<std::byte> record, const Control& control, const double value) -> std::vector<std::byte> { return stored(std::move(record), control, std::views::repeat(value, control.lanes)); }

auto shifted(const std::vector<std::byte>& record, const std::size_t bytes) -> std::vector<std::byte> {
    std::vector<std::byte> moved(record.size());
    std::ranges::copy(record | std::views::take(record.size() - bytes), moved.begin() + static_cast<std::ptrdiff_t>(bytes));
    return moved;
}

// --- [VERDICTS]

auto outliers(const std::span<const float> lanes, const std::span<const Property> properties) -> std::vector<std::string> {
    return properties | std::views::transform([&](const Property& property) {
        constexpr double half_step = 0x1p-11;
        const auto room = [](const double end) { return half_step * std::abs(end); };
        return std::views::indices(property.lanes)
             | std::views::filter([&, room](const std::size_t lane) {
                   const auto value = static_cast<double>(lanes[property.first + lane]);
                   return !(std::isfinite(value) && value >= property.least - room(property.least) && value <= property.most + room(property.most));
               })
             | std::views::transform([&](const std::size_t lane) { return std::format("{}[{}] is {}, outside {} to {}", property.name, lane, lanes[property.first + lane], property.least, property.most); })
             | std::ranges::to<std::vector>();
    }) | std::views::join
         | std::ranges::to<std::vector>();
}

}
