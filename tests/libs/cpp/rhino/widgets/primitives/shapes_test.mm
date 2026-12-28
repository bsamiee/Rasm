#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/registrations.hpp"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hpp"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/primitives/shapes.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rhino_host/evaluated_list.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An outline carries its fill gradient on its stroke, and only a closed one has a fill", "[rhino][display]") {
    const auto [shape, closed] = GENERATE(table<decltype(Primitive::shape), bool>(
        {{rhino_geometry_primitive{}, false},
            {rhino_ruler{.drawn_to = {.constant = 1.0}}, false},
            {rhino_path{.curve = {.places = {.count = 9U}, .degree = 1}}, false},
            {rhino_path{.curve = {.places = {.count = 9U}, .degree = 1, .flags = rhino_curve_flags_closed}}, true}}));
    CAPTURE(shape.index(), closed);
    ON::Begin();
    Rows rows{};
    rows.strings = {{range_key({}), ON_wString{}}};
    rows.geometries.emplace_back(std::make_shared<const ON_LineCurve>(ON_3dPoint::Origin, ON_3dPoint{4.0, 0.0, 0.0}));
    rows.scalars.resize(9U);
    rows.scalars[4].constant = 3.0;
    rows.scalars[6].constant = 4.0;
    rows.rails = {{.to = {.constant = 1.0}, .path = {.places = {.count = 9U}, .degree = 1}}};
    rows.stops = {{.position = {.constant = 1.0}, .color = {.argb = 0x40FF8000U}}, {.color = {.argb = 0xFF002040U}}};
    rows.gradients = {{.to = {.x = {.constant = 4.0}}, .stops = {.count = 2U}, .type = static_cast<rhino_gradient_type>(ON_GradientType::Linear)}};
    rows.primitives = {{.fill = {.count = 1U}, .shape = shape}};
    List list{values::Registration{test::display_callbacks}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    const auto& built = build(Reader{list, evaluation_for(list, 0U), 0U}, 0U);
    CHECK(built.strokes.size() == 1U);
    CHECK((built.fill != nullptr) == closed);
    REQUIRE(built.gradient.has_value());
    const auto colors = std::span{built.gradient->stops} | std::views::transform([](const ON_ColorStop& stop) static { return stop.m_color; });
    CHECK_THAT(colors, Catch::Matchers::RangeEquals(std::array{ON_Color{0, 32, 64, 0}, ON_Color{255, 128, 0, 191}}));
}

}
