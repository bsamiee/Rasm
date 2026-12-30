#pragma once

#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Budget : std::uint8_t { latency, ceiling, zero_tolerance, instructions };

enum class Polarity : std::uint8_t { lower, higher };

enum class Sampling : std::uint8_t { sampled, exact, context };

enum class Unit : std::uint8_t { nanoseconds, nanojoules, bytes };

struct Metric {
    Budget budget{Budget::latency};
    Polarity polarity{Polarity::lower};
    Sampling sampling{Sampling::sampled};
    std::optional<Unit> unit{};
};

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<std::string_view> defects{};
    std::vector<Call_site> sites{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, const std::map<std::string_view, Metric>& metrics) -> void;

}
