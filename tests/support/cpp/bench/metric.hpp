#pragma once

#include <cstdint>
#include <map>
#include <optional>
#include <string_view>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Budget : std::uint8_t { latency, ceiling, zero_tolerance, instructions };

enum class Polarity : std::uint8_t { lower, higher };

enum class Sampling : std::uint8_t { sampled, exact, context };

enum class Unit : std::uint8_t { nanoseconds, nanojoules, bytes, megapixels_per_second };

struct Metric {
    Budget budget{Budget::latency};
    Polarity polarity{Polarity::lower};
    Sampling sampling{Sampling::sampled};
    std::optional<Unit> unit{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, const std::map<std::string_view, Metric>& metrics) -> void;

}
