#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/arguments.hpp"
#include "rhino/registrations.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/primitives/primitives.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rhino_host/evaluated_list.hpp"
#include "testing/string_makers.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A fill gradient reaches the strokes of every outline, and a closed one also has a fill", "[rhino][display]") {
    const auto [kind, degree, closed] = GENERATE(table<rhino_primitive_kind, int, bool>(
        {{rhino_primitive_kind_geometry, 1, false},
            {rhino_primitive_kind_path, 1, false},
            {rhino_primitive_kind_path, 2, false},
            {rhino_primitive_kind_ruler, 2, false},
            {rhino_primitive_kind_path, 1, true}}));
    const auto type = GENERATE(ON_GradientType::Linear, ON_GradientType::Radial);
    CAPTURE(kind, degree, closed, type);
    ON::Begin();
    const ON_3dPoint from{-2.0, 0.0, 0.0};
    const ON_3dPoint to{4.0, 0.0, 0.0};
    Rows rows{};
    rows.strings = {{range_key({}), ON_wString{}}};
    rows.geometries.emplace_back(std::make_shared<const ON_LineCurve>(from, to));
    rows.scalars = {{.constant = from.x, .program = {}}, {}, {}, {}, {.constant = 3.0, .program = {}}, {}, {.constant = to.x, .program = {}}, {}, {}};
    auto& rail = rows.rails.emplace_back();
    rail.to.constant = 1.0;
    rail.path = {.places = {.first = 0U, .count = static_cast<std::uint32_t>(rows.scalars.size())}, .degree = degree, .flags = rhino_curve_flags_none};
    const rhino_path path{
        .curve = {.places = rail.path.places, .degree = degree, .flags = closed ? rhino_curve_flags_closed : rhino_curve_flags_none},
        .samples = {},
        .spans = {},
        .start_arrow = 0,
        .end_arrow = 0,
        .screen_rectangle = false,
        .reserved = {}
    };
    rhino_ruler ruler{};
    ruler.drawn_to = rail.to;
    rows.stops = {
        {.position = {.constant = 0.0, .program = {}}, .color_components = {}, .color = {.argb = 0xFF002040U}, .reserved = 0U},
        {.position = {.constant = 1.0, .program = {}}, .color_components = {}, .color = {.argb = 0x40FF8000U}, .reserved = 0U}
    };
    auto& gradient = rows.gradients.emplace_back();
    gradient.type = static_cast<rhino_gradient_type>(type);
    gradient.repeat.constant = 2.5;
    gradient.from.x.constant = from.x;
    gradient.to.x.constant = to.x;
    gradient.stops = {.first = 0U, .count = static_cast<std::uint32_t>(rows.stops.size())};
    const auto filled = [](const auto& shape) static { return Primitive{.fill = {.first = 0U, .count = 1U}, .shape = shape}; };
    rows.primitives.push_back(kind == rhino_primitive_kind_ruler ? filled(ruler) : kind == rhino_primitive_kind_geometry ? filled(rhino_geometry_primitive{}) : filled(path));
    List list{values::Registration{test::display_callbacks}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    const auto& built = build(Reader{list, evaluation_for(list, 0U), 0U}, 0U);
    REQUIRE(built.strokes.size() == 1U);
    REQUIRE(built.gradient.has_value());
    const auto& ramp = *built.gradient;
    CHECK(ramp.type == type);
    CHECK_THAT(ramp.repeat, Catch::Matchers::WithinAbs(2.5, ON_ZERO_TOLERANCE));
    CHECK_THAT(ramp.from.DistanceTo(from), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK_THAT(ramp.to.DistanceTo(to), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    const std::span stops{ramp.stops};
    const std::array expected{ON_Color{0, 32, 64, 0}, ON_Color{255, 128, 0, 191}};
    REQUIRE(stops.size() == expected.size());
    std::ranges::for_each(std::views::enumerate(std::views::zip(stops, expected)), [&](const auto& entry) {
        const auto& [index, stop] = entry;
        const auto& [actual, color] = stop;
        CAPTURE(index);
        CHECK(actual.m_color == color);
        CHECK_THAT(actual.m_position, Catch::Matchers::WithinAbs(static_cast<double>(index), ON_ZERO_TOLERANCE));
    });
    CHECK((built.fill != nullptr) == closed);
}

TEST_CASE("A label moved to another place keeps the run measured under its unchanged text key", "[rhino][display]") {
    const auto moved = GENERATE(-3.0, 4.0);
    CAPTURE(moved);
    const auto label_at = [](double x) static {
        rhino_label label{};
        label.at.x.constant = x;
        Rows rows{};
        rows.primitives = {Primitive{.shape = label}};
        return std::make_shared<const Rows>(std::move(rows));
    };
    List list{values::Registration{test::display_callbacks}, {}, {}, label_at(1.0)};
    const Reader reader{list, evaluation_for(list, 0U), 0U};
    const auto placed_key = build(reader, 0U).key;
    REQUIRE(placed_key.has_value());
    const Text_key measured{.lettering = {}, .values = 5U, .sizes = {12.0, 2.0}, .font = 0U};
    const ON_2dPoint extent{measured.sizes.front(), measured.sizes.back()};
    reader.cache(0U).text = Text{.key = measured, .run = Run{.lines = {}, .min = ON_2dPoint::Origin, .max = extent}};
    list.rows = label_at(moved);
    const auto& rebuilt = build(reader, 0U);
    REQUIRE(rebuilt.key != placed_key);
    REQUIRE((rebuilt.text && rebuilt.text->run));
    const auto& text = *rebuilt.text;
    CHECK(text.key == measured);
    CHECK(text.run->max == extent);
}

}
