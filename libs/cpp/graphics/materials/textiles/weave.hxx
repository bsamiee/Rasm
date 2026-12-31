#pragma once

#include <expected>
#include <optional>
#include <string>
#include <string_view>

#include <glaze/json/generic_fwd.hpp>

#include "graphics/materials/records.hxx"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto is_weaving_file(std::string_view text) -> bool;

auto weave_of(std::string_view text, const std::optional<glz::generic>& standing) -> std::expected<glz::generic, Refusal>;

auto weaving_file(const glz::generic& weave, const std::string& place) -> std::expected<std::string, Refusal>;

}

#pragma clang assume_nonnull end
