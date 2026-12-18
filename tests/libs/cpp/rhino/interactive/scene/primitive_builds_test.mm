#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <ranges>
#include <utility>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rhino::interactive::scene {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A fill gradient reaches the strokes of every outline and also grades the hatch of a closed one", "[rhino][display]") {
    const auto [kind, degree, closed] = GENERATE(table<rhino_primitive_kind, int, bool>(
        {{rhino_primitive_kind_geometry, 1, false},
            {rhino_primitive_kind_path, 1, false},
            {rhino_primitive_kind_path, 2, false},
            {rhino_primitive_kind_ruler, 2, false},
            {rhino_primitive_kind_path, 1, true}}));
    const auto type = GENERATE(ON_GradientType::Linear, ON_GradientType::Radial);
    CAPTURE(kind, degree, closed, type);
    ON::Begin();
    Rows rows{};
    rows.strings = {{key_of({}), ON_wString{}}};
    rows.geometries.emplace_back(std::make_shared<const ON_LineCurve>(ON_3dPoint{-2.0, 0.0, 0.0}, ON_3dPoint{4.0, 0.0, 0.0}));
    rows.scalars = {{.constant = -2.0, .program = {}}, {}, {}, {}, {.constant = 3.0, .program = {}}, {}, {.constant = 4.0, .program = {}}, {}, {}};
    auto& rail = rows.rails.emplace_back();
    rail.to.constant = 1.0;
    rail.places = {.first = 0U, .count = static_cast<std::uint32_t>(rows.scalars.size())};
    rail.degree = degree;
    rhino_path path{};
    path.places = rail.places;
    path.degree = degree;
    path.flags = closed ? rhino_path_flags_closed : rhino_path_flags_none;
    rhino_ruler ruler{};
    ruler.drawn_to = rail.to;
    rows.stops = {
        {.position = {.constant = 0.0, .program = {}}, .color_components = {}, .color = {.argb = 0xFF002040U}, .reserved = 0U},
        {.position = {.constant = 1.0, .program = {}}, .color_components = {}, .color = {.argb = 0x40FF8000U}, .reserved = 0U}
    };
    auto& gradient = rows.gradients.emplace_back();
    gradient.type = static_cast<rhino_gradient_type>(type);
    gradient.repeat.constant = 2.5;
    gradient.from.x = rows.scalars.front();
    gradient.to.x = rows.scalars[6];
    gradient.stops = {.first = 0U, .count = static_cast<std::uint32_t>(rows.stops.size())};
    auto& primitive = rows.primitives.emplace_back();
    primitive.fill = {.first = 0U, .count = 1U};
    primitive.shape = kind == rhino_primitive_kind_ruler      ? decltype(primitive.shape){ruler}
                      : kind == rhino_primitive_kind_geometry ? decltype(primitive.shape){rhino_geometry_primitive{}}
                                                              : decltype(primitive.shape){path};
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    evaluation.tracks.resize(list.rows->rails.size());
    evaluation.built.resize(list.rows->primitives.size());
    const auto& built = build(Reader{list, evaluation, 0U}, 0U);
    REQUIRE(built.strokes.size() == 1U);
    REQUIRE(built.gradient.has_value());
    const auto& ramp = *built.gradient;
    CHECK(ramp.type == type);
    CHECK_THAT(ramp.repeat, Catch::Matchers::WithinAbs(2.5, ON_ZERO_TOLERANCE));
    CHECK_THAT(ramp.from.DistanceTo(ON_3dPoint{-2.0, 0.0, 0.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK_THAT(ramp.to.DistanceTo(ON_3dPoint{4.0, 0.0, 0.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    REQUIRE(ramp.stops.Count() == 2);
    const std::array expected{ON_Color{0, 32, 64, 0}, ON_Color{255, 128, 0, 191}};
    std::ranges::for_each(std::views::enumerate(expected), [&](const auto& item) {
        const auto& [index, color] = item;
        const auto& stop = ramp.stops[static_cast<int>(index)];
        CHECK(stop.m_color == color);
        CHECK_THAT(stop.m_position, Catch::Matchers::WithinAbs(static_cast<double>(index), ON_ZERO_TOLERANCE));
    });
    CHECK((built.fill && built.fill->GetGradientType() == type) == closed);
}

TEST_CASE("A label moved to another place keeps the run measured under its unchanged text key", "[rhino][display]") {
    const auto moved = GENERATE(-3.0, 4.0);
    CAPTURE(moved);
    const auto rows_at = [](double x) {
        rhino_label label{};
        label.at.x.constant = x;
        Rows rows{};
        rows.primitives = {Primitive{.shape = label}};
        return List_snapshot{.rows = std::make_shared<const Rows>(std::move(rows))};
    };
    const List_snapshot placed = rows_at(1.0);
    const List_snapshot replaced = rows_at(moved);
    Text measured{};
    measured.key.values = 5U;
    measured.key.sizes = {12.0, 2.0};
    Evaluation evaluation{};
    evaluation.built.resize(1U);
    const auto placed_key = build(Reader{placed, evaluation, 0U}, 0U).key;
    REQUIRE(placed_key.has_value());
    evaluation.built.front().text = measured;
    const auto& rebuilt = build(Reader{replaced, evaluation, 0U}, 0U);
    REQUIRE(rebuilt.key != placed_key);
    REQUIRE(rebuilt.text.has_value());
    CHECK(rebuilt.text->key == measured.key);
}

}
