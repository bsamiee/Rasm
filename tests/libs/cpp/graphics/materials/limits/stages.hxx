#pragma once

#include <initializer_list>
#include <string_view>

namespace limits {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto expect_bounded_at_limits(std::string_view stage) -> void;

auto expect_refused_past_limits(std::string_view stage) -> void;

auto expect_bounded_behind_fields(std::string_view stage) -> void;

auto expect_controls_shown(std::string_view stage, std::initializer_list<std::string_view> chains, std::initializer_list<std::string_view> varying) -> void;

}
