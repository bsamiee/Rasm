#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/document/documents.h"
#include "rhino/document/history.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "An exhausted undo budget culls down to the requested floor and never below it", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& doc = *document();
    doc.EnableUndoRecording(true);
    std::ranges::for_each(std::views::indices(3), [&doc](int index) {
        const auto record = doc.BeginUndoRecordEx(L"Add point");
        REQUIRE(record != 0U);
        const auto end = [&doc, record] { return doc.EndUndoRecord(record); };
        auto close = boost::scope::make_scope_exit(end);
        REQUIRE(doc.AddPointObject(ON_3dPoint{static_cast<double>(index), 0.0, 0.0}) != nullptr);
        close.set_active(false);
        REQUIRE(end());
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

TEST_CASE("History edge batches require Rhino's main thread even when empty", "[rhino][document]") {
    ON::Begin();
    const auto kind = GENERATE(rhino_history_value_kind_poly_edges, rhino_history_value_kind_subd_edge_chains);
    CAPTURE(kind);
    auto storage = std::make_unique<ON_HistoryRecord>();
    CRhinoHistory history{*static_cast<ON_HistoryRecord**>(std::inout_ptr(storage))};
    REQUIRE(storage == nullptr);
    const rhino_object absent{.document = CRhinoDoc::NullRuntimeSerialNumber, .id = {}};
    const rhino_curve_proxy segment{
        .curve = {.object = absent, .component = {}}, .reserved0 = 0U, .real_curve = {}, .sub_curve = {}, .proxy = {}, .segment_edge = {}, .segment_trim = {}, .reversed = false, .reserved1 = {}
    };
    constexpr std::array parameters{0.0, 1.0};
    constexpr std::int32_t id{1};
    const rhino_poly_edge edge{.segments = &segment, .parameters = parameters.data(), .segment_count = 1U, .parameter_count = parameters.size(), .evaluation_mode = 0, .reserved = 0U};
    const rhino_subd_edge_chain chain{.subd = absent, .reserved = 0U, .edges = &id, .count = 1U};
    const auto* rows = kind == rhino_history_value_kind_poly_edges ? static_cast<const void*>(&edge) : &chain;
    const auto declined = test::off_main_thread([&] { return std::array{rhino_history_values_write(&history, kind, 0, rows, 1U), rhino_history_values_write(&history, kind, 0, nullptr, 0U)}; });
    CHECK(declined == std::array{rhino_status_declined, rhino_status_declined});
    CHECK(rhino_history_values_write(&history, kind, 0, rows, 1U) == rhino_status_missing);
}

TEST_CASE("History owns independent geometry copies and a bad replacement cannot destroy the previous slot", "[rhino][document]") {
    ON::Begin();
    auto storage = std::make_unique<ON_HistoryRecord>();
    const auto* const record = storage.get();
    CRhinoHistory history{*static_cast<ON_HistoryRecord**>(std::inout_ptr(storage))};
    REQUIRE(storage == nullptr);
    constexpr int slot = 7;
    const auto write = [&history](std::span<const ON_Geometry* const> sources) {
        return rhino_history_values_write(&history, rhino_history_value_kind_geometries, slot, std::as_bytes(sources).data(), sources.size());
    };
    ON_LineCurve segment{ON_3dPoint::Origin, ON_3dPoint{3.0, 4.0, 0.0}};
    ON_Point point{ON_3dPoint{1.0, 2.0, 3.0}};
    REQUIRE(write(std::array<const ON_Geometry*, 2>{&segment, &point}) == rhino_status_done);
    REQUIRE(segment.Scale(2.0));
    std::array<const ON_Geometry*, 3> broken{&point, &segment, &point};
    broken[GENERATE(0UZ, 1UZ, 2UZ)] = nullptr;
    CHECK(write(broken) == rhino_status_invalid);
    ON_SimpleArray<const ON_Geometry*> preserved;
    REQUIRE(record->GetGeometryValues(slot, preserved) == 2);
    const auto* curve = ON_Curve::Cast(preserved[0]);
    REQUIRE(curve != nullptr);
    double length{};
    REQUIRE(curve->GetLength(&length));
    CHECK_THAT(length, Catch::Matchers::WithinAbs(std::hypot(3.0, 4.0), ON_ZERO_TOLERANCE));
    const auto* saved = ON_Point::Cast(preserved[1]);
    REQUIRE(saved != nullptr);
    CHECK(saved != &point);
    CHECK_THAT(saved->point.DistanceTo(point.point), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}
