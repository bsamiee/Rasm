#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <span>

#pragma clang assume_nonnull begin

namespace graphics::shading {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto unlimited = std::numeric_limits<double>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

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

template <typename Number>
constexpr auto limit(const auto& control, std::size_t offset, std::uint32_t count, auto least, auto most) -> Limit {
    constexpr auto number = [](std::span<const std::byte> place) static {
        Number held{};
        std::ranges::copy(place.first(sizeof(held)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
        return static_cast<double>(held);
    };
    return {.control = std::data(control), .offset = offset, .stride = sizeof(Number), .count = count, .number = number, .least = static_cast<double>(least), .most = static_cast<double>(most)};
}

template <typename Record>
auto limits_of() -> std::span<const Limit>;

template <auto List>
auto limits_in() -> std::span<const Limit>;

}

#pragma clang assume_nonnull end
