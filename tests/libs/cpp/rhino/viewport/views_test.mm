#include <catch2/catch_test_macros.hpp>

#include <cstdint>
#include <thread>

#include "rhino/viewport/views.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A worker cannot reach a view or the application settings", "[rhino][viewport]") {
    constexpr std::int32_t canary = -7;
    rhino_world_axes_icon icon{.axis_length = canary, .label_radius = canary};
    void* content = &icon;
    auto settings = rhino_status_done;
    auto view = rhino_status_done;
    std::jthread{[&] {
        settings = rhino_world_axes_icon_read(&icon);
        view = rhino_view_content_read(1U, &content);
    }}.join();
    CHECK(settings == rhino_status_declined);
    CHECK(view == rhino_status_declined);
    CHECK(content == nullptr);
}
