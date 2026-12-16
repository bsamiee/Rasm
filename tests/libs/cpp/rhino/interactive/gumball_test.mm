#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <array>
#include <cstddef>
#include <cstdint>
#include <utility>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/gumball.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An invalid gumball fails before the headless drag refusal and publishes no transform", "[abi][rhino][gumball][host]") {
    const auto [controls, cuts, extensions, object_count, direction_count, expected] =
        GENERATE(Catch::Generators::table<rhino_gumball_control_flags, std::uint32_t, std::uint32_t, std::size_t, std::size_t, rhino_status>(
            {{rhino_gumball_control_flags_translate_x, 0U, 0U, 0U, 0U, rhino_status_unsupported},
                {static_cast<rhino_gumball_control_flags>(1U << 17U), 0U, 0U, 0U, 0U, rhino_status_invalid},
                {rhino_gumball_control_flags_translate_x, 8U, 0U, 0U, 0U, rhino_status_invalid},
                {rhino_gumball_control_flags_translate_x, 0U, 3U, 0U, 0U, rhino_status_invalid},
                {rhino_gumball_control_flags_translate_x, 0U, 0U, 1U, 0U, rhino_status_invalid},
                {rhino_gumball_control_flags_translate_x, 0U, 0U, 0U, 1U, rhino_status_invalid}}));
    CAPTURE(std::to_underlying(controls), cuts, extensions, object_count, direction_count);
    const test::Headless_document opened;
    REQUIRE(opened.ready());
    rhino_gumball request{};
    request.document = opened.ownership.get();
    request.object_count = object_count;
    request.direction_count = direction_count;
    request.appearance.controls = controls;
    request.appearance.cut_axes = cuts;
    request.appearance.extend_axes = extensions;
    request.frame.plane = {
        .origin = {}, .xaxis = {1.0, 0.0, 0.0}, .yaxis = {0.0, 1.0, 0.0}, .zaxis = {0.0, 0.0, 1.0}, .equation = {0.0, 0.0, 1.0, 0.0}
    };
    request.frame.scale_grip_distance = {.x = 1.0, .y = 2.0, .z = 3.0};
    request.frame.scale_mode = 1;
    rhino_gumball_drag drag{};
    drag.frame = request.frame;
    drag.mode = 11;
    CHECK(rhino_gumball_drag_run(&request, &drag, {.context = nullptr, .receive = [](void*, const void*, std::size_t) {}}) == expected);
    CHECK(drag.frame.scale_mode == 0);
    CHECK(std::array{drag.frame.scale_grip_distance.x, drag.frame.scale_grip_distance.y, drag.frame.scale_grip_distance.z} == std::array{0.0, 0.0, 0.0});
    CHECK(drag.mode == 0);
}
