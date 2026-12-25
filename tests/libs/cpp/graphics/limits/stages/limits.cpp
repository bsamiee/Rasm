#include "limits.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <limits>
#include <ranges>
#include <utility>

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
    typed(control.scalar, [&]<typename T>(T) {
        const auto bytes = lanes | std::views::transform([](const double value) static { return std::bit_cast<std::array<std::byte, sizeof(T)>>(static_cast<T>(value)); });
        std::ranges::copy(bytes | std::views::join, std::span{record}.subspan(control.offset).begin());
        return 0;
    });
    return record;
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

auto Outlier::excess() const -> double { return std::isfinite(value) ? std::max(least - value, value - most) : HUGE_VAL; }

auto outliers(const std::span<const float> lanes, const std::span<const Property> properties) -> std::vector<Outlier> {
    constexpr double half_step = 0x1p-11;
    return properties | std::views::transform([&](const Property& property) {
        const auto held = lanes.subspan(property.first, property.lanes)
                          | std::views::transform([&](const float value) { return Outlier{std::string{property.name}, static_cast<double>(value), property.least, property.most}; });
        return std::ranges::max(held, {}, &Outlier::excess);
    }) | std::views::filter([](const Outlier& worst) static {
        return worst.excess() > half_step * std::max(std::abs(worst.least), std::abs(worst.most));
    }) | std::ranges::to<std::vector>();
}

}
