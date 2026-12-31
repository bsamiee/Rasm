#include <array>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "rhino/registrations.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/primitives/shapes.hxx"
#include "rhino/widgets/text/lettering.hxx"
#include "rhino_host/evaluated_list.hxx"
#include "testing/string_makers.hxx"
#include "testing/tolerance.hxx"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A fill gradient reaches the strokes of every outline, and a closed one also has a fill", "[rhino][display]") {
    const auto [shape, degree, closed] = GENERATE(table<decltype(Primitive::shape), int, bool>(
        {{rhino_geometry_primitive{}, 1, false},
            {rhino_path{.curve = {.places = {.count = 9U}, .degree = 1}}, 1, false},
            {rhino_path{.curve = {.places = {.count = 9U}, .degree = 2}}, 2, false},
            {rhino_ruler{.drawn_to = {.constant = 1.0}}, 2, false},
            {rhino_path{.curve = {.places = {.count = 9U}, .degree = 1, .flags = rhino_curve_flags_closed}}, 1, true}}));
    const auto type = GENERATE(ON_GradientType::Linear, ON_GradientType::Radial);
    CAPTURE(shape.index(), degree, closed, type);
    ON::Begin();
    const ON_3dPoint from{-2.0, 0.0, 0.0};
    const ON_3dPoint to{4.0, 0.0, 0.0};
    Rows rows{};
    rows.strings = {{range_key({}), ON_wString{}}};
    rows.geometries.emplace_back(std::make_shared<const ON_LineCurve>(from, to));
    rows.scalars.resize(9U);
    rows.scalars[0].constant = from.x;
    rows.scalars[4].constant = 3.0;
    rows.scalars[6].constant = to.x;
    rows.tracks = {{.to = {.constant = 1.0}, .path = {.places = {.count = 9U}, .degree = degree}}};
    rows.stops = {{.color = {.argb = 0xFF002040U}}, {.position = {.constant = 1.0}, .color = {.argb = 0x40FF8000U}}};
    rows.gradients = {{.from = {.x = {.constant = from.x}}, .to = {.x = {.constant = to.x}}, .repeat = {.constant = 2.5}, .stops = {.count = 2U}, .type = static_cast<rhino_gradient_type>(type)}};
    rows.primitives = {{.fill = {.count = 1U}, .shape = shape}};
    List list{values::Registration{test::display_callbacks}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    const auto& built = build(Reader{list, evaluation_for(list, 0U), 0U}, 0U);
    CHECK(built.strokes.size() == 1U);
    CHECK((built.fill != nullptr) == closed);
    REQUIRE(built.gradient.has_value());
    const auto& ramp = *built.gradient;
    CHECK(ramp.type == type);
    CHECK_THAT(ramp.repeat, Catch::Matchers::WithinAbs(2.5, ON_ZERO_TOLERANCE));
    CHECK_THAT(ramp.from.DistanceTo(from), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK_THAT(ramp.to.DistanceTo(to), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    const std::span stops{ramp.stops};
    CHECK_THAT(
        stops | std::views::transform([](const ON_ColorStop& stop) static { return stop.m_color; }), Catch::Matchers::RangeEquals(std::array{ON_Color{0, 32, 64, 0}, ON_Color{255, 128, 0, 191}}));
    CHECK_THAT(stops | std::views::transform([](const ON_ColorStop& stop) static { return stop.m_position; }), Catch::Matchers::RangeEquals(std::array{0.0, 1.0}, test::Tolerance{ON_ZERO_TOLERANCE}));
}

TEST_CASE("A label moved to another place keeps the run measured under its unchanged text key", "[rhino][display]") {
    const auto moved = GENERATE(-3.0, 4.0);
    CAPTURE(moved);
    const auto label_at = [](double x) static {
        Rows rows{};
        rows.primitives = {{.shape = rhino_label{.at = {.x = {.constant = x}}}}};
        return std::make_shared<const Rows>(std::move(rows));
    };
    List list{values::Registration{test::display_callbacks}, {}, {}, label_at(1.0)};
    const Reader reader{list, evaluation_for(list, 0U), 0U};
    const auto placed_key = build(reader, 0U).key;
    REQUIRE(placed_key.has_value());
    const Text_key measured{.lettering = {}, .values = 5U, .sizes = {12.0, 2.0}, .font = 0U};
    const ON_2dPoint extent{12.0, 2.0};
    reader.cache(0U).text = Text{.key = measured, .run = Run{.lines = {}, .min = ON_2dPoint::Origin, .max = extent}};
    list.rows = label_at(moved);
    const auto& rebuilt = build(reader, 0U);
    REQUIRE(rebuilt.key != placed_key);
    REQUIRE((rebuilt.text && rebuilt.text->run));
    CHECK(rebuilt.text->key == measured);
    CHECK(rebuilt.text->run->max == extent);
}

}
