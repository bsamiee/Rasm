#include <catch2/catch_test_macros.hpp>

#include <bit>
#include <utility>

#include "rhino/document/annotation.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino_host/headless_document.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A reference or deleted layer is refused for dimensions and leaves the assigned one in use", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& doc = *document();
    auto& table = doc.m_layer_table;
    const auto add = [&table](bool reference) {
        const int index = table.AddLayer(reference);
        REQUIRE(index >= 0);
        return index;
    };
    const auto assigned = table[add(false)].Id();
    auto& properties = doc.Properties();
    properties.SetUseDimensionLayer(true, assigned);
    const auto reference = table[add(true)].Id();
    const auto doomed = add(false);
    const auto deleted = table[doomed].Id();
    REQUIRE(table.DeleteLayers(1, &doomed, true) == 1);
    CHECK(rhino_dimension_layer_set(serial(), std::bit_cast<rhino_uuid>(reference)) == rhino_status_invalid);
    CHECK(rhino_dimension_layer_set(serial(), std::bit_cast<rhino_uuid>(deleted)) == rhino_status_missing);
    CHECK(properties.UseDimensionLayer());
    CHECK(properties.DimensionLayerId() == assigned);
}

TEST_CASE_METHOD(test::Headless_document, "An assigned dimension layer reads back until a nil id turns its use off and keeps the id", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& doc = *document();
    auto& table = doc.m_layer_table;
    const int index = table.AddLayer();
    REQUIRE(index >= 0);
    const auto id = table[index].Id();
    const auto read = [this] {
        rhino_uuid layer{};
        const auto status = rhino_dimension_layer_read(serial(), &layer);
        return std::pair{status, std::bit_cast<ON_UUID>(layer)};
    };
    REQUIRE(rhino_dimension_layer_set(serial(), std::bit_cast<rhino_uuid>(id)) == rhino_status_done);
    CHECK(read() == std::pair{rhino_status_done, id});
    REQUIRE(rhino_dimension_layer_set(serial(), rhino_uuid{}) == rhino_status_done);
    CHECK(read() == std::pair{rhino_status_done, ON_nil_uuid});
    const auto& properties = doc.Properties();
    CHECK_FALSE(properties.UseDimensionLayer());
    CHECK(properties.DimensionLayerId() == id);
}
