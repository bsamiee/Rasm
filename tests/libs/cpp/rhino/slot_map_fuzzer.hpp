#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string>

namespace rhino::values {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string>;

}
