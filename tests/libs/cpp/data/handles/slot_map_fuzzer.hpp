#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string>

namespace data::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string>;

}
