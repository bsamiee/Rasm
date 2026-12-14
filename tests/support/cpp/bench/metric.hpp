#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string_view>

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Budget : std::uint8_t {
    latency,
    ceiling,
    zero_tolerance,
    instructions,
};

enum class Polarity : std::uint8_t {
    lower,
    higher,
};

enum class Sampling : std::uint8_t {
    sampled,
    exact,
    context,
};

enum class Unit : std::uint8_t {
    nanoseconds,
    nanojoules,
    bytes,
    megapixels_per_second,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Metric {
    std::string_view name;
    Budget budget{Budget::latency};
    Polarity polarity{Polarity::lower};
    Sampling sampling{Sampling::sampled};
    std::optional<Unit> unit{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, std::span<const Metric> metrics) -> void;

}
