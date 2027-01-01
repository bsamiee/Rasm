#include <algorithm>
#include <array>
#include <bit>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <opennurbs.h>

#include "rhino/document/annotation.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A leader transfers its spline independently of its cache and draws its scaled landing only when enabled", "[rhino][annotation]") {
    const bool landing = GENERATE(true, false);
    ON_DimStyle style{ON_DimStyle::Default};
    style.SetLeaderCurveType(ON_DimStyle::leader_curve_type::Spline);
    style.SetLeaderHasLanding(landing);
    style.SetLeaderLandingLength(3.0);
    const std::array points{ON_3dPoint::Origin, ON_3dPoint{2.0, 5.0, 0.0}, ON_3dPoint{6.0, -1.0, 0.0}, ON_3dPoint{9.0, 3.0, 0.0}};
    ON_Leader leader;
    REQUIRE(leader.Create(L"Slope", &style, static_cast<int>(points.size()), points.data(), ON_Plane::World_xy, false, 0.0));
    std::vector<std::pair<rhino_annotation_display, std::unique_ptr<ON_Geometry>>> rows;
    auto take = [&rows](const rhino_annotation_display& row, std::unique_ptr<ON_Geometry> geometry) { rows.emplace_back(row, std::move(geometry)); };
    const auto receiver = test::taking_geometry<rhino_annotation_display>(take);
    CHECK(rhino_annotation_display_read(&leader, &style, 0.0, receiver) == rhino_status_out_of_range);
    CHECK(rows.empty());
    constexpr double scale = 2.0;
    REQUIRE(rhino_annotation_display_read(&leader, &style, scale, receiver) == rhino_status_done);
    REQUIRE(rows.size() == 1UZ);
    const auto& [display, geometry] = rows.front();
    CHECK(display.arc_count == 0U);
    REQUIRE(leader.LeaderHasLanding(&style) == landing);
    REQUIRE(display.line_count == static_cast<unsigned>(landing));
    std::ranges::for_each(std::span{display.lines}.first(display.line_count), [&](const rhino_line& line) {
        ON_Line expected;
        REQUIRE(leader.LandingLine3d(&style, scale, expected));
        CHECK(std::bit_cast<ON_3dPoint>(line.from) == expected.from);
        CHECK(std::bit_cast<ON_3dPoint>(line.to) == expected.to);
    });
    const auto* const cached = leader.Curve(&style);
    REQUIRE(cached != nullptr);
    const auto* const spline = ON_NurbsCurve::Cast(geometry.get());
    REQUIRE(spline != nullptr);
    REQUIRE(spline != cached);
    const auto parameter = cached->Domain().Mid();
    const auto midpoint = cached->PointAt(parameter);
    leader.DeleteCurve();
    REQUIRE(spline->IsValid());
    CHECK(spline->PointAt(parameter) == midpoint);
}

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
