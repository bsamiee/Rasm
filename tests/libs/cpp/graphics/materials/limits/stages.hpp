#pragma once

#include <string_view>

namespace limits {

// --- [LAWS] ----------------------------------------------------------------------------

auto expect_bounded_at_limits(std::string_view stage) -> void;

auto expect_refused_past_limits(std::string_view stage) -> void;

auto expect_bounded_behind_fields(std::string_view stage) -> void;

auto expect_controls_shown(std::string_view stage) -> void;

}
