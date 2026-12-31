#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include "rhino/buffers.h"
#include "rhino/document/documents.h"
#include "rhino/errors.h"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Closing a headless document retires only its runtime serial", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto* const live = &*document();
    const auto retired = [&] {
        const test::Headless_document another;
        REQUIRE(another.ready());
        auto& isolated = *another.document();
        CHECK(&isolated != live);
        CHECK(another.serial() != serial());
        REQUIRE(isolated.AddPointObject(ON_3dPoint::Origin) != nullptr);
        return another.serial();
    }();
    CHECK(CRhinoDoc::FromRuntimeSerialNumber(retired) == nullptr);
    const test::Headless_document closed;
    REQUIRE(closed.ready());
    REQUIRE(CRhinoDoc::CloseDocument(closed.serial()));
    CHECK_FALSE(closed.document());
    CHECK_FALSE(closed.ready());
    const auto still_live = document();
    REQUIRE(still_live.has_value());
    REQUIRE(&*still_live == live);
    REQUIRE(still_live->AddPointObject(ON_3dPoint{1.0, 0.0, 0.0}) != nullptr);
    CHECK(test::off_main_thread([this] {
        const test::Headless_document on_worker;
        return on_worker.serial() == CRhinoDoc::NullRuntimeSerialNumber && !on_worker.document() && !on_worker.ready() && !document();
    }));
}

TEST_CASE_METHOD(test::Headless_document, "The save in progress is read only on Rhino's main thread", test::Headless_document::tags) {
    REQUIRE(ready());
    unsigned deliveries{};
    CHECK(test::worker_then_caller(rhino_document_file_write_read, serial(), test::counting_rows(deliveries)) == std::array{rhino_status_declined, rhino_status_missing});
    CHECK(deliveries == 0U);
}

TEST_CASE("A terminated file target cannot silently select a prefix of the requested path", "[rhino][document]") {
    ON::Begin();
    const CRhinoFileWriteOptions options;
    unsigned deliveries{};
    const auto write = [&](rhino_text path) {
        return rhino_document_file_write(CRhinoDoc::NullRuntimeSerialNumber, &options, path, rhino_write_flags_none, rhino_write_flags_none, test::counting_rows(deliveries));
    };
    CHECK(write(test::nul_split_text(3UZ)) == rhino_status_invalid);
    CHECK(write(test::nul_split_text(1UZ)) == rhino_status_missing);
    CHECK(deliveries == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "An exhausted undo budget culls down to the requested floor and never below it", test::Headless_document::tags) {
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
    rhino_undo_records records{.bytes = 1U, .count = 1U, .culled = 1U};
    SECTION("The floor takes precedence over the budget up to the widest signed count") {
        const auto [floor, kept] = GENERATE_COPY(table<std::uint32_t, std::optional<int>>({{1U, 1}, {2U, 2}, {3U, 3}, {widest, std::nullopt}}));
        CAPTURE(floor);
        const auto remaining = kept.value_or(before);
        REQUIRE(rhino_undo_records_cull(serial(), floor, 1U, &records) == rhino_status_done);
        CHECK(doc.UndoRecordCount() == remaining);
        CHECK(std::cmp_equal(records.culled, before - remaining));
        CHECK(std::cmp_equal(records.count, remaining));
        CHECK(records.bytes == doc.UndoRecordMemorySize());
    }
    SECTION("A floor that would narrow to a negative number cannot discard any history") {
        const auto floor = GENERATE_COPY(widest + 1U, std::numeric_limits<std::uint32_t>::max());
        CAPTURE(floor);
        CHECK(rhino_undo_records_cull(serial(), floor, 1U, &records) == rhino_status_out_of_range);
        CHECK(records.culled == 0U);
        CHECK(records.bytes == 0U);
        CHECK(doc.UndoRecordCount() == before);
    }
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
