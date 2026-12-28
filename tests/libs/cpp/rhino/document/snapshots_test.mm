#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include "rhino/document/snapshots.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Snapshot names distinguish invalid input from an absent snapshot across reads and changes", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto [name, expected] = GENERATE(
        table<rhino_text, rhino_status>({{test::nul_split_text(0UZ), rhino_status_invalid}, {test::nul_split_text(1UZ), rhino_status_missing}, {test::nul_split_text(3UZ), rhino_status_invalid}}));
    CAPTURE(name.count);
    const auto document_serial = serial();
    const rhino_snapshot_request request{.name = name, .client = {}, .width = 0, .height = 0, .kind = rhino_snapshot_read_kind_clients, .reserved = 0U};
    const rhino_snapshot_change change{.name = name, .kind = rhino_snapshot_change_kind_client_partial_restore, .reserved = 0U, .data = {.client_partial_restore = {}}};
    unsigned deliveries{};
    ON_Viewport camera;
    CHECK(rhino_snapshot_read(document_serial, &request, test::counting_rows(deliveries)) == expected);
    CHECK(deliveries == 0U);
    CHECK(rhino_snapshot_camera_read(document_serial, name, &camera) == expected);
    CHECK(rhino_snapshot_change_apply(document_serial, &change) == expected);
}

TEST_CASE_METHOD(test::Headless_document, "A snapshot text value that is empty or holds a NUL is refused before its snapshot is looked up", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto [value, expected] = GENERATE(table<rhino_text, rhino_status>(
        {{rhino_text{}, rhino_status_missing},
            {test::nul_split_text(1UZ), rhino_status_missing},
            {test::nul_split_text(0UZ), rhino_status_invalid},
            {test::nul_split_text(3UZ), rhino_status_invalid}}));
    CAPTURE(value.units, value.count);
    const auto name = test::nul_split_text(1UZ);
    const rhino_text_pair pair{.key = name, .value = value};
    const rhino_snapshot_change change{.name = name, .kind = rhino_snapshot_change_kind_texts, .reserved = 0U, .data = {.texts = {.pairs = &pair, .count = 1UZ, .replaces = false, .reserved = {}}}};
    CHECK(rhino_snapshot_change_apply(serial(), &change) == expected);
}
