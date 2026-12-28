#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <span>
#include <string_view>
#include <vector>

extern "C" {
#include "graphics/imaging/painting/stippling.h"
#include "graphics/scheduling/plan.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Dots held from the frame before start the rounds in place of the darkness of the picture", "[painting]") {
    constexpr imaging_stipple stipple{.dots = 1000U, .rounds = 1U, .greatest_radius = 0.01F, .carrying = 1.0F, .relaxation = 1.0F, .power = 1.0F, .stretch = 1.0F};
    const auto counted = [&](std::uint64_t held, std::string_view function) {
        const scheduling_request request{.width = 256U, .height = 128U, .held = held | (std::uint64_t{1} << imaging_stipple_role_picture)};
        std::vector<std::byte> storage(imaging_stipple_plan(&stipple, &request, nullptr, 0U, nullptr));
        REQUIRE(!storage.empty());
        REQUIRE(imaging_stipple_plan(&stipple, &request, storage.data(), storage.size(), nullptr) == storage.size());
        const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
#pragma clang unsafe_buffer_usage begin
        const std::span passes{plan.passes, plan.pass_count};
#pragma clang unsafe_buffer_usage end
        return std::ranges::count(passes, function, [](const scheduling_pass& pass) static { return std::string_view{pass.function}; });
    };
    constexpr auto kept = std::uint64_t{1} << imaging_stipple_role_start;
    CHECK(counted(0U, "imaging_stipple_total") == 8);
    CHECK(counted(0U, "imaging_stipple_start") == 1);
    CHECK(counted(kept, "imaging_stipple_total") == 0);
    CHECK(counted(kept, "imaging_stipple_start") == 0);
    CHECK(counted(kept, "imaging_stipple_move") == 1);
}

TEST_CASE("Rounds past the most a frame has time for are refused by name", "[painting]") {
    constexpr imaging_stipple stipple{.dots = 10U, .rounds = 255U, .greatest_radius = 0.01F, .stretch = 1.0F};
    constexpr scheduling_request request{.width = 64U, .height = 64U, .held = std::uint64_t{1} << imaging_stipple_role_picture};
    scheduling_refusal refusal{};
    CHECK(imaging_stipple_plan(&stipple, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "rounds");
}

}
