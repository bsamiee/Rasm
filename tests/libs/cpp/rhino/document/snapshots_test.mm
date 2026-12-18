#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstddef>
#include <cstdint>

#include "rhino/document/snapshots.h"
#include "rhino/headless_document.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Snapshot names distinguish invalid input from an absent snapshot across reads and changes", "[rhino][document]") {
    REQUIRE(ready());
    constexpr std::array<std::uint16_t, 3> units{u'S', 0U, u'X'};
    const auto [count, expected] = GENERATE(table<std::size_t, rhino_status>({{0UZ, rhino_status_invalid}, {1UZ, rhino_status_missing}, {3UZ, rhino_status_invalid}}));
    CAPTURE(count);
    const rhino_text name{.units = units.data(), .count = count};
    const rhino_snapshot_request request{.name = name, .client = {}, .width = 0, .height = 0, .kind = rhino_snapshot_read_kind_clients, .reserved = 0U};
    const rhino_snapshot_change change{
        .name = name,
        .kind = rhino_snapshot_change_kind_client_partial_restore,
        .reserved = 0U,
        .data = {.client_partial_restore = {.client = {}, .partial = false, .reserved = {}}},
    };
    unsigned deliveries{};
    const rhino_rows rows{.context = &deliveries, .receive = [](void* context, const void*, std::size_t) static { ++*static_cast<unsigned*>(context); }};
    ON_Viewport camera;
    CHECK(rhino_snapshot_read(ownership.get(), &request, rows) == expected);
    CHECK(deliveries == 0U);
    CHECK(rhino_snapshot_camera_read(ownership.get(), name, &camera) == expected);
    CHECK(rhino_snapshot_change_apply(ownership.get(), &change) == expected);
}

TEST_CASE_METHOD(test::Headless_document, "A snapshot text value that is empty or holds a NUL is refused before its snapshot is looked up", "[rhino][document]") {
    REQUIRE(ready());
    constexpr std::array<std::uint16_t, 3> units{u'v', 0U, u'w'};
    const auto [absent, count, expected] = GENERATE(
        table<bool, std::size_t, rhino_status>({{true, 0UZ, rhino_status_missing}, {false, 1UZ, rhino_status_missing}, {false, 0UZ, rhino_status_invalid}, {false, 3UZ, rhino_status_invalid}}));
    CAPTURE(absent, count);
    const rhino_text name{.units = units.data(), .count = 1UZ};
    const rhino_text_pair pair{.key = name, .value = {.units = absent ? nullptr : units.data(), .count = count}};
    const rhino_snapshot_change change{.name = name, .kind = rhino_snapshot_change_kind_texts, .reserved = 0U, .data = {.texts = {.pairs = &pair, .count = 1UZ, .replaces = false, .reserved = {}}}};
    CHECK(rhino_snapshot_change_apply(ownership.get(), &change) == expected);
}
