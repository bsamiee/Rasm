#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>

#include "rhino/errors.h"
#include "rhino/render/sessions.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A renderer ends its session from its own thread, leaves disposal to the main one, and steers it from there alone", "[rhino][render]") {
    ON::Begin();
    constexpr std::array steered{rhino_status_declined, rhino_status_missing};
    constexpr std::array ended{rhino_status_missing, rhino_status_missing};
    const auto [command, expected] = GENERATE_COPY(table<rhino_render_session_command, std::array<rhino_status, 2>>(
        {{rhino_render_session_command_pause, steered},
            {rhino_render_session_command_resume, steered},
            {rhino_render_session_command_stop, steered},
            {rhino_render_session_command_close, steered},
            {rhino_render_session_command_complete, ended},
            {rhino_render_session_command_cancel, ended},
            {rhino_render_session_command_fail, ended},
            {rhino_render_session_command_dispose, std::array{rhino_status_done, rhino_status_missing}}}));
    CAPTURE(command);
    CHECK(test::worker_then_caller(rhino_render_session_control, test::new_uuid(), command) == expected);
}
