#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstddef>
#include <cstdint>

#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/viewport/captures.h"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/frames.h"
#include "rhino/viewport/modes.h"
#include "rhino/viewport/views.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto whole = test::nul_split_text(1UZ);
constexpr auto truncated = test::nul_split_text(3UZ);

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Calls on views, frames, previews and display modes refuse a worker before they look anything up", "[rhino][viewport]") {
    ON::Begin();
    CRhinoViewport viewport;
    CRhinoDisplayPipeline pipeline{viewport};
    const auto absent = test::new_uuid();
    unsigned deliveries{};
    const auto rows = test::counting_rows(deliveries);
    constexpr std::array refused{rhino_status_declined, rhino_status_missing};

    rhino_view_capture capture{};
    capture.view.viewport = &viewport.VP();
    CHECK(test::worker_then_caller(rhino_view_capture_read, &capture, rows) == refused);
    CHECK(test::worker_then_caller(rhino_display_pipelines_reset, 0U) == refused);
    CHECK(test::worker_then_caller(rhino_display_mode_copy, absent, absent, false) == refused);

    rhino_preview preview{};
    preview.kind = GENERATE(rhino_preview_kind_silhouette, rhino_preview_kind_technical_wires);
    preview.object.id = absent;
    CHECK(test::worker_then_caller(rhino_preview_draw, &pipeline, &preview) == refused);

    const rhino_frame_image image{.mode = &absent, .mask = {.kind = rhino_frame_mask_kind_wires, .scale = 1}, .width = 4, .height = 7, .kind = rhino_frame_image_kind_mask};
    CHECK(test::worker_then_caller(rhino_frame_image_read, &pipeline, &image, rows) == refused);
    const rhino_frame_nested nested{.mode = &absent};
    CHECK(test::worker_then_caller(rhino_frame_draw_nested, &pipeline, &nested) == refused);

    rhino_frame frame{};
    CHECK(test::off_main_thread(rhino_frame_read, &pipeline, ON_ZERO_TOLERANCE, false, &frame, nullptr, rhino_rows{}) == rhino_status_declined);
    rhino_view_aids aids{};
    CHECK(test::off_main_thread(rhino_view_aids_exchange, nullptr, &aids) == rhino_status_declined);
    DisplayAttrsMgrListDesc description;
    CHECK(test::off_main_thread(rhino_display_mode_read, &description, nullptr, rows, rows) == rhino_status_declined);
    const rhino_mode_edit nothing{};
    CHECK(test::off_main_thread(rhino_display_mode_edit_apply, &description, &nothing) == rhino_status_declined);
    CHECK(deliveries == 0U);
}

TEST_CASE("A bitmap to draw takes packed or padded rows and refuses a row cut short or split inside a pixel", "[rhino][viewport]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto [stride, length, expected] = GENERATE(table<std::size_t, std::size_t, rhino_status>(
        {{0UZ, 16UZ, rhino_status_done}, {12UZ, 24UZ, rhino_status_done}, {0UZ, 15UZ, rhino_status_invalid}, {4UZ, 8UZ, rhino_status_invalid}, {9UZ, 18UZ, rhino_status_invalid}}));
    CAPTURE(stride, length);
    std::array<std::uint8_t, 24> pixels{};
    const rhino_drawing drawing{
        .kind = rhino_drawing_kind_bitmap,
        .reserved = 0U,
        .data = {
            .bitmap = {
                .data = pixels.data(),
                .length = length,
                .stride = stride,
                .region = {.x = 0, .y = 0, .width = 2, .height = 2},
                .format = rhino_pixel_format_bgra8,
                .pixel_size = sizeof(std::uint32_t),
                .bottom_up = false
            }
        }
    };
    rhino_handle handle{};
    CHECK(rhino_drawing_add(library.ownership.get(), &drawing, &handle) == expected);
}

TEST_CASE("An embedded NUL in a section, key, or value refuses a whole mode edit, its settings included", "[rhino][viewport]") {
    ON::Begin();
    const auto field = GENERATE(&rhino_mode_row::section, &rhino_mode_row::key, &rhino_mode_row::value);
    const DisplayAttrsMgrListDesc* const added = CRhinoDisplayAttrsMgr::AppendNewEntry();
    REQUIRE(added != nullptr);
    REQUIRE(added->m_pAttrs != nullptr);
    const auto removed = boost::scope::make_scope_exit([id = added->m_pAttrs->Id()] { CRhinoDisplayAttrsMgr::RemoveEntry(id); });
    DisplayAttrsMgrListDesc description{*added};
    rhino_mode_settings settings{};
    REQUIRE(rhino_display_mode_read(&description, &settings, {}, {}) == rhino_status_done);
    const auto original = settings.ssao_radius_multiplier;
    settings.ssao_radius_multiplier = original + 1.0;
    rhino_mode_row row{.section = whole, .key = whole, .value = whole};
    row.*field = truncated;
    rhino_mode_edit edit{};
    edit.settings = &settings;
    edit.rows = &row;
    edit.row_count = 1UZ;
    CHECK(rhino_display_mode_edit_apply(&description, &edit) == rhino_status_invalid);
    REQUIRE(rhino_display_mode_read(&description, &settings, {}, {}) == rhino_status_done);
    CHECK_THAT(settings.ssao_radius_multiplier, Catch::Matchers::WithinAbs(original, 0.0));
}
