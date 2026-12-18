#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <span>

#include "rhino/document/history.h"
#include "rhino/headless_document.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "An exhausted undo budget protects the newest edits up to the requested floor", "[rhino][document]") {
    REQUIRE(ready());
    const auto serial = ownership.get();
    document->EnableUndoRecording(true);
    std::array<ON_UUID, 3> ids{};
    std::ranges::for_each(std::views::indices(ids.size()), [&](std::size_t index) {
        const auto record = document->BeginUndoRecordEx(L"Add point");
        REQUIRE(record != 0U);
        const auto* point = document->AddPointObject(ON_3dPoint{static_cast<double>(index), 0.0, 0.0});
        REQUIRE(point != nullptr);
        ids[index] = point->ModelObjectId();
        REQUIRE(document->EndUndoRecord(record));
    });
    const auto before = document->UndoRecordCount();
    REQUIRE(before >= 3);
    rhino_undo_result result{.remaining_bytes = 1U, .records_removed = 1, .reserved = 0U};
    SECTION("The floor takes precedence over the budget") {
        const auto floor = GENERATE(1U, 2U, 3U);
        REQUIRE(rhino_undo_cull(serial, floor, 1U, &result) == rhino_status_done);
        CHECK(result.records_removed == before - static_cast<int>(floor));
        CHECK(result.remaining_bytes == document->UndoRecordMemorySize());
        REQUIRE(document->UndoRecordCount() == static_cast<int>(floor));
        std::ranges::for_each(ids | std::views::reverse | std::views::take(floor), [&](const ON_UUID& id) {
            REQUIRE(document->Undo());
            const auto active = document->CurrentUndoRecordSerialNumber();
            CAPTURE(active);
            REQUIRE((active == 0U || document->EndUndoRecord(active)));
            CHECK(CRhinoObject::FromId(serial, id) == nullptr);
        });
        CHECK(std::ranges::all_of(std::span{ids}.first(ids.size() - floor), [serial](const ON_UUID& id) { return CRhinoObject::FromId(serial, id) != nullptr; }));
    }
    SECTION("A floor that would narrow to a negative number cannot discard any history") {
        CHECK(rhino_undo_cull(serial, std::numeric_limits<std::uint32_t>::max(), 1U, &result) == rhino_status_out_of_range);
        CHECK(result.records_removed == 0);
        CHECK(result.remaining_bytes == 0U);
        CHECK(document->UndoRecordCount() == before);
    }
}

TEST_CASE("History owns independent geometry copies and a bad replacement cannot destroy the previous slot", "[rhino][document]") {
    ON::Begin();
    auto storage = std::make_unique<ON_HistoryRecord>();
    auto* transfer = storage.get();
    CRhinoHistory history{transfer};
    REQUIRE(transfer == nullptr);
    const auto* const record = storage.release();
    constexpr int slot = 7;
    ON_LineCurve segment{ON_3dPoint::Origin, ON_3dPoint{3.0, 4.0, 0.0}};
    ON_Point point{ON_3dPoint{1.0, 2.0, 3.0}};
    const std::array<const ON_Geometry*, 2> sources{&segment, &point};
    REQUIRE(rhino_history_values_write(&history, rhino_history_value_kind_geometries, slot, std::as_bytes(std::span{sources}).data(), sources.size()) == rhino_status_done);
    REQUIRE(segment.Scale(2.0));
    std::array<const ON_Geometry*, 3> broken{&point, &segment, &point};
    broken[GENERATE(0UZ, 1UZ, 2UZ)] = nullptr;
    CHECK(rhino_history_values_write(&history, rhino_history_value_kind_geometries, slot, std::as_bytes(std::span{broken}).data(), broken.size()) == rhino_status_invalid);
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
