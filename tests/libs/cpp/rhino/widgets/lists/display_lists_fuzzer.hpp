#pragma once

#include <cstdint>
#include <optional>
#include <span>

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Mismatch : std::uint8_t { acceptance, text, depth, result };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<Mismatch>;

}
