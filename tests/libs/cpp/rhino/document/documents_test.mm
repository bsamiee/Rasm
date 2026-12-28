#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/document/documents.h"
#include "rhino/errors.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "An exhausted undo budget culls down to the requested floor, and a floor past the count Rhino takes culls nothing", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& doc = *document();
    doc.EnableUndoRecording(true);
    std::ranges::for_each(std::views::indices(3), [&doc](int index) {
        const auto record = doc.BeginUndoRecordEx(L"Add point");
        const auto* const point = doc.AddPointObject(ON_3dPoint{static_cast<double>(index), 0.0, 0.0});
        REQUIRE((point != nullptr && doc.EndUndoRecord(record)));
    });
    const auto before = doc.UndoRecordCount();
    REQUIRE(before >= 3);
    constexpr auto widest = static_cast<std::uint32_t>(std::numeric_limits<int>::max());
    const auto [floor, status, kept] = GENERATE_COPY(table<std::uint32_t, rhino_status, std::optional<int>>(
        {{1U, rhino_status_done, 1}, {2U, rhino_status_done, 2}, {widest, rhino_status_done, std::nullopt}, {widest + 1U, rhino_status_out_of_range, std::nullopt}}));
    CAPTURE(floor);
    rhino_undo_records records{};
    CHECK(rhino_undo_records_cull(serial(), floor, 1U, &records) == status);
    CHECK(doc.UndoRecordCount() == kept.value_or(before));
    CHECK(std::cmp_equal(records.culled, before - kept.value_or(before)));
}

TEST_CASE_METHOD(test::Headless_document, "Snapshot names distinguish invalid input from an absent snapshot across reads and changes", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto [name, expected] = GENERATE(
        table<rhino_text, rhino_status>({{test::nul_split_text(0UZ), rhino_status_invalid}, {test::nul_split_text(1UZ), rhino_status_missing}, {test::nul_split_text(3UZ), rhino_status_invalid}}));
    CAPTURE(name.count);
    const auto document_serial = serial();
    constexpr bool partial{true};
    bool held{};
    unsigned deliveries{};
    ON_3dmView view;
    CHECK(rhino_snapshot_data_read(document_serial, name, {}, test::counting_rows(deliveries)) == expected);
    CHECK(deliveries == 0U);
    CHECK(rhino_snapshot_view_read(document_serial, name, &view) == expected);
    CHECK(rhino_snapshot_data_write(document_serial, name, {}, nullptr, 0U) == expected);
    CHECK(rhino_snapshot_client_partial_restore_set(document_serial, name, {}, &partial, &held) == expected);
}
