#include <bit>
#include <optional>
#include <utility>

#include <catch2/catch_test_macros.hpp>

#include "rhino/document/annotation.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino_host/headless_document.hxx"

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

TEST_CASE_METHOD(test::Headless_document, "An assigned dimension layer reads back until a nil id turns its use off and keeps the id", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& doc = *document();
    auto& table = doc.m_layer_table;
    const int index = table.AddLayer();
    REQUIRE(index >= 0);
    const auto id = table[index].Id();
    const auto held = [this](const std::optional<ON_UUID>& next) {
        const auto wanted = std::bit_cast<rhino_uuid>(next.value_or(ON_nil_uuid));
        rhino_uuid layer{};
        const auto status = rhino_dimension_layer_set(serial(), next ? &wanted : nullptr, &layer);
        return std::pair{status, std::bit_cast<ON_UUID>(layer)};
    };
    CHECK(held(id) == std::pair{rhino_status_done, id});
    CHECK(held(std::nullopt) == std::pair{rhino_status_done, id});
    CHECK(held(ON_nil_uuid) == std::pair{rhino_status_done, ON_nil_uuid});
    CHECK(held(std::nullopt) == std::pair{rhino_status_done, ON_nil_uuid});
    const auto& properties = doc.Properties();
    CHECK_FALSE(properties.UseDimensionLayer());
    CHECK(properties.DimensionLayerId() == id);
}
