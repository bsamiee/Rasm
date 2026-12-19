#pragma once

#include <cstdint>
#include <expected>
#include <span>

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Mismatch : std::uint8_t { input, acceptance, text, depth, result };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto replay_list(std::span<const std::uint8_t> bytes) -> std::expected<bool, Mismatch>;

}
