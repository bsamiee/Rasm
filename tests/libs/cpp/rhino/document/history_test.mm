#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>
#include <utility>

#include "rhino/document/history.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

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
    std::int32_t refused{};
    const auto write = [&](const void* first, std::size_t count) { return rhino_history_values_write(&history, kind, 0, first, count, &refused); };
    const auto declined = test::off_main_thread([&] { return std::array{write(rows, 1U), write(nullptr, 0U)}; });
    CHECK(declined == std::array{rhino_status_declined, rhino_status_declined});
    CHECK(refused == -1);
    CHECK(write(rows, 1U) == rhino_status_missing);
}

TEST_CASE("History owns independent geometry copies and a bad replacement cannot destroy the previous slot", "[rhino][document]") {
    ON::Begin();
    auto storage = std::make_unique<ON_HistoryRecord>();
    const auto* const record = storage.get();
    CRhinoHistory history{*static_cast<ON_HistoryRecord**>(std::inout_ptr(storage))};
    REQUIRE(storage == nullptr);
    constexpr int slot = 7;
    std::int32_t refused{};
    const auto write = [&](std::span<const ON_Geometry* const> sources) {
        return rhino_history_values_write(&history, rhino_history_value_kind_geometries, slot, std::as_bytes(sources).data(), sources.size(), &refused);
    };
    ON_LineCurve segment{ON_3dPoint::Origin, ON_3dPoint{3.0, 4.0, 0.0}};
    const ON_Point point{ON_3dPoint{1.0, 2.0, 3.0}};
    REQUIRE(write(std::array<const ON_Geometry*, 2>{&segment, &point}) == rhino_status_done);
    CHECK(refused == -1);
    REQUIRE(segment.Scale(2.0));
    std::array<const ON_Geometry*, 3> broken{&point, &segment, &point};
    const auto missing = GENERATE(0UZ, 1UZ, 2UZ);
    broken[missing] = nullptr;
    CHECK(write(broken) == rhino_status_invalid);
    CHECK(std::cmp_equal(refused, missing));
    ON_SimpleArray<const ON_Geometry*> preserved;
    REQUIRE(record->GetGeometryValues(slot, preserved) == 2);
    const auto* curve = ON_Curve::Cast(preserved[0]);
    REQUIRE(curve != nullptr);
    CHECK_THAT(curve->PointAtEnd().DistanceTo(ON_3dPoint{3.0, 4.0, 0.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    const auto* saved = ON_Point::Cast(preserved[1]);
    REQUIRE(saved != nullptr);
    CHECK(saved != &point);
    CHECK_THAT(saved->point.DistanceTo(point.point), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}
