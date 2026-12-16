#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string_view>

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string_view>;

}
