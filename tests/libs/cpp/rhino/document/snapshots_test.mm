#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstdint>
#include <span>

#include "rhino/headless_document.hpp"
#include "rhino/document/snapshots.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Snapshot edits distinguish empty text from deletion and leave a rejected batch untouched", "[rhino][document]") {
    REQUIRE(ready());
    auto& properties = document->Properties();
    REQUIRE(properties.SaveSnapshot(L"S"));
    REQUIRE(properties.SnapshotsSetUserString(L"S", L"A", L"original"));
    REQUIRE(properties.SnapshotsSetUserString(L"S", L"B", L"removed"));
    REQUIRE(properties.SnapshotsSetUserString(L"S", L"C", L"omitted"));
    constexpr std::array<std::uint16_t, 4> units{u'S', u'A', u'B', u'\0'};
    const auto keys = std::span{units};
    std::array pairs{
        rhino_text_pair{.key = {.units = keys.subspan<1>().data(), .count = 1U}, .value = {.units = keys.last<1>().data(), .count = 0U}},
        rhino_text_pair{.key = {.units = keys.subspan<2>().data(), .count = 1U}, .value = {}}
    };
    const bool replace = GENERATE(false, true);
    const rhino_snapshot_change change{.name = {.units = keys.data(), .count = 1U}, .kind = rhino_snapshot_change_kind_texts, .reserved = 0U,
        .data = {.texts = {.pairs = pairs.data(), .count = pairs.size(), .replaces = replace, .reserved = {}}}};
    ON_wString value;
    SECTION("A patch preserves omitted keys and a replacement removes them") {
        REQUIRE(rhino_snapshot_change_apply(ownership.get(), &change) == rhino_status_done);
        REQUIRE(properties.SnapshotsGetUserString(L"S", L"A", value));
        CHECK(value.IsEmpty());
        CHECK_FALSE(properties.SnapshotsGetUserString(L"S", L"B", value));
        CHECK(properties.SnapshotsGetUserString(L"S", L"C", value) == !replace);
    }
    SECTION("A late invalid key preserves all original entries") {
        pairs.back().key = {};
        CHECK(rhino_snapshot_change_apply(ownership.get(), &change) == rhino_status_invalid);
        REQUIRE(properties.SnapshotsGetUserString(L"S", L"A", value));
        CHECK(value.EqualOrdinal(L"original", false));
        REQUIRE(properties.SnapshotsGetUserString(L"S", L"B", value));
        CHECK(value.EqualOrdinal(L"removed", false));
        REQUIRE(properties.SnapshotsGetUserString(L"S", L"C", value));
        CHECK(value.EqualOrdinal(L"omitted", false));
    }
}
