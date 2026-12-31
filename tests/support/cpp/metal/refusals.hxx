#pragma once

#include <catch2/catch_test_macros.hpp>

#include <cstddef>
#include <string_view>
#include <type_traits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
auto refuses(std::size_t (*planner)(const Record*, const scheduling_request*, void*, std::size_t, scheduling_refusal*), const std::type_identity_t<Record>& record, std::string_view control) -> void {
    constexpr scheduling_request request{.width = 32U, .height = 32U};
    scheduling_refusal refusal{};
    CHECK(planner(&record, &request, nullptr, 0UZ, &refusal) == 0UZ);
    CHECK(graphics::scheduling::spelled(refusal.control) == control);
}

}
