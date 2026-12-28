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
    constexpr rhino_snapshot_edit edit{.kind = rhino_snapshot_edit_kind_client_partial_restore, .reserved = 0U, .data = {.client_partial_restore = {}}};
    unsigned deliveries{};
    ON_3dmView view;
    CHECK(rhino_snapshot_clients_read(document_serial, name, test::counting_rows(deliveries)) == expected);
    CHECK(rhino_snapshot_client_data_read(document_serial, name, {}, test::counting_rows(deliveries)) == expected);
    CHECK(rhino_snapshot_thumbnail_read(document_serial, name, 1, 1, test::counting_rows(deliveries)) == expected);
    CHECK(deliveries == 0U);
    CHECK(rhino_snapshot_view_read(document_serial, name, &view) == expected);
    CHECK(rhino_snapshot_edit_apply(document_serial, name, &edit) == expected);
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
    const rhino_snapshot_edit edit{.kind = rhino_snapshot_edit_kind_texts, .reserved = 0U, .data = {.texts = {.pairs = &pair, .count = 1UZ}}};
    CHECK(rhino_snapshot_edit_apply(serial(), name, &edit) == expected);
}
