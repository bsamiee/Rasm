#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>
#include <memory>
#include <span>
#include <utility>

#include "rhino/document/history.h"
#include "rhino/errors.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("History keeps copies of the geometry it is given, and a list with a missing row names it and leaves the slot as it was", "[rhino][document]") {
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
    const auto missing = GENERATE(0UZ, 2UZ);
    broken[missing] = nullptr;
    CHECK(write(broken) == rhino_status_invalid);
    CHECK(std::cmp_equal(refused, missing));
    ON_SimpleArray<const ON_Geometry*> preserved;
    REQUIRE(record->GetGeometryValues(slot, preserved) == 2);
    const auto* const curve = ON_Curve::Cast(preserved[0]);
    REQUIRE(curve != nullptr);
    CHECK_THAT(curve->PointAtEnd().DistanceTo(ON_3dPoint{3.0, 4.0, 0.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK(ON_Point::Cast(preserved[1]) != nullptr);
}
