#include <catch2/catch_test_macros.hpp>

#include <bit>

#include "rhino/headless_document.hpp"
#include "rhino/document/annotation.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "An unusable dimension layer leaves the previous assignment intact", "[rhino][document]") {
    REQUIRE(ready());
    auto& table = document->m_layer_table;
    const int current = table.AddLayer();
    REQUIRE(current >= 0);
    const auto id = table[current].Id();
    auto& properties = document->Properties();
    properties.SetUseDimensionLayer(true, id);
    SECTION("A reference layer is present but cannot receive dimensions") {
        const int reference = table.AddLayer(true);
        REQUIRE(reference >= 0);
        REQUIRE(table[reference].IsReference());
        CHECK(rhino_dimension_layer_set(ownership.get(), std::bit_cast<rhino_uuid>(table[reference].Id())) == rhino_status_invalid);
    }
    SECTION("An id left behind by a deleted layer is missing") {
        const int removed = table.AddLayer();
        REQUIRE(removed >= 0);
        const auto stale = std::bit_cast<rhino_uuid>(table[removed].Id());
        REQUIRE(table.DeleteLayers(1, &removed, true) == 1);
        CHECK(rhino_dimension_layer_set(ownership.get(), stale) == rhino_status_missing);
    }
    CHECK(properties.UseDimensionLayer());
    CHECK(properties.DimensionLayerId() == id);
}
