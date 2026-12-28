#include <catch2/catch_test_macros.hpp>

#include <bit>

#include "rhino/document/annotation.h"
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
    const auto assign = [this](const ON_UUID& layer) {
        const auto wanted = std::bit_cast<rhino_uuid>(layer);
        rhino_uuid held{};
        return rhino_dimension_layer_set(serial(), &wanted, &held);
    };
    CHECK(assign(reference) == rhino_status_invalid);
    CHECK(assign(deleted) == rhino_status_missing);
    CHECK(properties.UseDimensionLayer());
    CHECK(properties.DimensionLayerId() == assigned);
}
