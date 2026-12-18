#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/string_makers.hpp"
#include "catch2/tolerance.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/top_view.hpp"
#include "rhino/values/registrations.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto since = Clock::time_point{std::chrono::seconds{10}};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto literal = [](double value) { return rhino_operation{.constant = value, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = rhino_operation_kind_constant, .second = 0U}; };

constexpr auto opcode = [](rhino_operation_kind kind, std::uint32_t component = 0U, std::uint32_t axis = 0U, std::uint32_t second = 0U) {
    return rhino_operation{.constant = 0.0, .ordinate = 0.0, .component = component, .axis = axis, .kind = kind, .second = second};
};

constexpr auto scalar = [](std::uint32_t count) { return rhino_scalar{.constant = 0.0, .program = {.first = 0U, .count = count}}; };

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A nested difference is evaluated before the outer product and quotient", "[rhino][evaluation]") {
    const auto value = GENERATE(range(-5, 6));
    const auto divisor = GENERATE(-4.0, 2.0);
    CAPTURE(value, divisor);
    Rows rows{};
    rows.operations = {
        literal(11.0), literal(value), literal(3.0), opcode(rhino_operation_kind_subtract), opcode(rhino_operation_kind_multiply), literal(divisor), opcode(rhino_operation_kind_divide)
    };
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    evaluation.stack.resize(3U);
    const double expected = (11.0 * value - 33.0) / divisor;
    CHECK_THAT(evaluate(Reader{list, evaluation, 0U}, scalar(static_cast<std::uint32_t>(list.rows->operations.size()))), Catch::Matchers::WithinAbs(expected, 0.0));
}

TEST_CASE("Modifier queries require every requested bit and reject an empty mask", "[rhino][evaluation]") {
    const auto [held, mask, expected] = GENERATE(table<std::uint32_t, std::uint32_t, double>({{0b1011U, 0b0011U, 1.0}, {0b0001U, 0b0011U, 0.0}, {0b1011U, 0U, 0.0}}));
    Rows rows{};
    rows.operations = {opcode(rhino_operation_kind_modifier, mask)};
    List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    list.interaction.modifiers = held;
    Evaluation evaluation{};
    evaluation.stack.resize(1U);
    CAPTURE(held, mask);
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 0U}, scalar(1U)), Catch::Matchers::WithinAbs(expected, 0.0));
}

TEST_CASE("A position read through the reader's frame differs per reading part", "[rhino][evaluation]") {
    const auto program = scalar(1U);
    const auto source = GENERATE(-8.0, 12.0);
    const auto kind = GENERATE(rhino_operation_kind_placed, rhino_operation_kind_screen);
    const auto offsets = GENERATE(std::array{2.0, 7.0}, std::array{-4.0, 0.5});
    CAPTURE(source, kind, offsets);
    Rows rows{};
    rows.parts.resize(3U);
    rows.styles.resize(1U);
    rows.operations = {kind == rhino_operation_kind_placed ? opcode(kind, 2U, 0U) : rhino_operation{.constant = source, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = kind, .second = 0U}};
    rows.scalars = {program};
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(*prepared))};
    Evaluation& evaluation = evaluation_for(list, 0U);
    evaluation.revision = 1U;
    evaluation.screen = ON_Xform::IdentityTransformation;
    evaluation.unproject = ON_Xform::IdentityTransformation;
    evaluation.placements[2].frame.origin = ON_3dPoint{source, 0.0, 0.0};
    std::ranges::for_each(std::views::enumerate(offsets), [&](const auto& entry) {
        const auto [index, offset] = entry;
        evaluation.placements[static_cast<std::size_t>(index)].frame.inverse = ON_Xform::TranslationTransformation(-offset, 0.0, 0.0);
        CHECK_THAT(evaluate(Reader{list, evaluation, static_cast<std::uint32_t>(index)}, program), Catch::Matchers::WithinAbs(source - offset, 0.0));
    });
}

TEST_CASE("A preview and its ghost keep independent values after an edit", "[rhino][evaluation]") {
    const auto program = scalar(3U);
    Rows rows{};
    rows.components.resize(1U);
    rows.operations = {opcode(rhino_operation_kind_component), literal(3.0), opcode(rhino_operation_kind_multiply)};
    rows.scalars = {program};
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(*prepared))};
    const auto original = GENERATE(-2.0, 3.0);
    const auto target = GENERATE(0.0, 7.0);
    list.values = {{.current = original, .initial = original, .requested = original}};
    const Reader reader{list, viewless(list, since), 0U};
    REQUIRE_THAT(evaluate(reader, program), Catch::Matchers::WithinAbs(original * 3.0, 0.0));
    track(list, 0U, target, target + 1.0);
    const Reader edited{list, viewless(list, since), 0U};
    const auto reads =
        GENERATE_COPY(std::array{std::pair{Source::initial, original}, std::pair{Source::current, target}}, std::array{std::pair{Source::current, target}, std::pair{Source::initial, original}});
    std::ranges::for_each(reads, [&](const std::pair<Source, double>& read) {
        const auto [source, value] = read;
        CAPTURE(source);
        CHECK_THAT(evaluate(edited.at(source), program), Catch::Matchers::WithinAbs(value * 3.0, 0.0));
    });
}

TEST_CASE("Cubic easing follows the time coordinate of the curve and allows overshoot", "[rhino][evaluation]") {
    const int step = GENERATE(range(1, 10));
    const double height = GENERATE(1.0, 2.0);
    CAPTURE(step, height);
    const auto elapsed = std::chrono::milliseconds{step * step * step};
    const double t = step / 10.0;
    const double share = t * t * t + 3.0 * height * t * (1.0 - t);
    rhino_transition transition{};
    transition.seconds = 1.0;
    transition.y1 = height;
    transition.y2 = height;
    transition.easing = rhino_easing_bezier;
    Rows rows{};
    rows.scale = 1.0;
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    list.values = {{.current = 10.0, .initial = 10.0, .requested = 10.0}};
    REQUIRE(ease(list, 0U, std::array{30.0}, transition, since).has_value());
    CHECK_THAT(Reader(list, viewless(list, since + elapsed), 0U).value(0U), Catch::Matchers::WithinAbs(std::lerp(10.0, 30.0, share), 1e-10));
}

TEST_CASE("A transition longer than the clock can count settles at the end of time", "[rhino][evaluation]") {
    const auto seconds = GENERATE(1.0e12, 1.0e300, std::numeric_limits<double>::max());
    CAPTURE(seconds);
    rhino_transition transition{};
    transition.seconds = seconds;
    transition.easing = rhino_easing_linear;
    REQUIRE(transition_of(transition).has_value());
    Rows rows{};
    rows.scale = 1.0;
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    list.values = {{.current = 10.0, .initial = 10.0, .requested = 10.0}};
    REQUIRE(ease(list, 0U, std::array{30.0}, transition, since).has_value());
    CHECK(list.settled == Clock::time_point::max());
}

TEST_CASE("A spring refuses a bounce that leaves it without positive damping", "[rhino][evaluation]") {
    const std::expected<void, values::Rhino_error> accepted{};
    const std::expected<void, values::Rhino_error> refused{std::unexpect, values::Rhino_error::invalid};
    const auto [bounce, outcome] = GENERATE_COPY(table<double, std::expected<void, values::Rhino_error>>(
        {{-0.5, accepted}, {0.0, accepted}, {0.9, accepted}, {-1.0, refused}, {1.0, refused}, {1.5, refused}, {std::numeric_limits<double>::quiet_NaN(), refused}}));
    CAPTURE(bounce);
    rhino_transition transition{};
    transition.seconds = 0.5;
    transition.rest = 0.001;
    transition.bounce = bounce;
    transition.easing = rhino_easing_spring;
    CHECK(transition_of(transition).transform([](const rhino_transition&) static {}) == outcome);
}

TEST_CASE("Gradient paint clamps at endpoints and interpolates between authored stops", "[rhino][evaluation]") {
    const auto [span, offset, mix] = GENERATE(
        table<double, double, double>({{4.0, -1.0, 0.0}, {4.0, 0.0, 0.0}, {4.0, 1.5, 0.375}, {4.0, 2.5, 0.625}, {4.0, 4.0, 1.0}, {4.0, 5.0, 1.0}, {0.0, -1.0, 0.0}, {0.0, 0.0, 0.0}, {0.0, 0.5, 1.0}}));
    const auto start = GENERATE(-3.0, 2.0);
    const auto end = start + span;
    const auto at = start + offset;
    const double red = 255.0 * (1.0 - mix);
    const double blue = 255.0 * mix;
    rhino_style style{};
    std::span{style.states}[rhino_style_state_idle].fill = {
        .at = {.constant = at, .program = {}}, .stops = {.first = 0U, .count = 2U}, .color_components = {}, .color = {.argb = 0xFF00FF00U}, .reserved = 0U
    };
    Rows rows{};
    rows.stops = {
        {.position = {.constant = start, .program = {}}, .color_components = {}, .color = {.argb = 0xFFFF0000U}, .reserved = 0U},
        {.position = {.constant = end, .program = {}}, .color_components = {}, .color = {.argb = 0xFF0000FFU}, .reserved = 0U}
    };
    rows.styles = {style};
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    const auto fill = style_look_of(list, evaluation, 0U, rhino_style_state_idle).fill;
    CAPTURE(start, end, at);
    const auto channels = std::array{static_cast<double>(fill.Red()), static_cast<double>(fill.Green()), static_cast<double>(fill.Blue()), static_cast<double>(fill.Alpha())};
    CHECK_THAT(channels, Catch::Matchers::RangeEquals(std::array{red, 0.0, blue, 0.0}, test::Tolerance{1.0}));
}

TEST_CASE("HSVA paint overrides the fallback color and maps opacity to Rhino transparency", "[rhino][evaluation]") {
    const auto alpha = GENERATE(range(-1, 10)) / 8.0;
    const double transparency = 255.0 * (1.0 - std::clamp(alpha, 0.0, 1.0));
    rhino_style style{};
    std::span{style.states}[rhino_style_state_idle].fill = {.at = {}, .stops = {}, .color_components = {.first = 0U, .count = 4U}, .color = {.argb = 0xFFFF0000U}, .reserved = 0U};
    Rows rows{};
    rows.scalars = {{.constant = (2.0 * std::numbers::pi) / 3.0, .program = {}}, {.constant = 1.0, .program = {}}, {.constant = 0.5, .program = {}}, {.constant = alpha, .program = {}}};
    rows.styles = {style};
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    const auto color = style_look_of(list, evaluation, 0U, rhino_style_state_idle).fill;
    CAPTURE(alpha);
    const auto channels = std::array{static_cast<double>(color.Red()), static_cast<double>(color.Green()), static_cast<double>(color.Blue()), static_cast<double>(color.Alpha())};
    CHECK_THAT(channels, Catch::Matchers::RangeEquals(std::array{0.0, 127.5, 0.0, transparency}, test::Tolerance{1.0}));
}

TEST_CASE("A sibling shows the highest priority state of its own group", "[rhino][evaluation]") {
    const auto [presence, flags, marked, press, hovered, expected] =
        GENERATE(table<rhino_presence_flags, rhino_part_flags, Mark_state, std::optional<Press>, std::optional<std::uint32_t>, rhino_style_state>(
            {{rhino_presence_flags_disabled, rhino_part_flags_none, {.selected = true}, Press{0U, true}, 0U, rhino_style_state_disabled},
                {rhino_presence_flags_none, rhino_part_flags_disabled, {.selected = true}, Press{0U, true}, 0U, rhino_style_state_disabled},
                {rhino_presence_flags_none, rhino_part_flags_none, {.selected = true, .locked = true}, Press{0U, true}, 0U, rhino_style_state_disabled},
                {rhino_presence_flags_none, rhino_part_flags_none, {.selected = true}, Press{0U, true}, 0U, rhino_style_state_faulted},
                {rhino_presence_flags_none, rhino_part_flags_none, {.selected = true}, Press{0U, false}, 0U, rhino_style_state_pressed},
                {rhino_presence_flags_none, rhino_part_flags_none, {.selected = true}, std::nullopt, 0U, rhino_style_state_selected},
                {rhino_presence_flags_none, rhino_part_flags_none, {}, std::nullopt, 0U, rhino_style_state_hover},
                {rhino_presence_flags_none, rhino_part_flags_none, {}, Press{2U, true}, 2U, rhino_style_state_idle}}));
    Rows rows{};
    rows.parts.resize(3U);
    rows.parts[0].flags = flags;
    rows.parts[2].group = 2U;
    rows.facts.resize(3U);
    rows.presence = presence;
    List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    list.marked = {marked, {}, {}};
    CAPTURE(magic_enum::enum_flags_name(presence), magic_enum::enum_flags_name(flags), marked.selected, marked.locked, press.has_value(), hovered, expected);
    REQUIRE(state_of(list, 1U, Interaction{.hovered = hovered, .pressed = press}) == expected);
}

TEST_CASE("A choice highlights its siblings only while its value is selected", "[rhino][evaluation]") {
    const auto [current, expected] = GENERATE(table<double, rhino_style_state>({{2.0, rhino_style_state_selected}, {3.0, rhino_style_state_idle}}));
    Rows rows{};
    rows.parts.resize(2U);
    rows.parts[0].input.choice = 2.0;
    rows.parts[0].input.kind = rhino_input_kind_choose;
    rows.facts.resize(2U);
    List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    list.values = {{.current = current}};
    list.marked.resize(2U);
    CAPTURE(current);
    REQUIRE(state_of(list, 1U, {}) == expected);
}

TEST_CASE("Scale curves map physical landmarks to fractions and back", "[rhino][evaluation]") {
    const auto [start, end, kind, parameter, fraction, expected] = GENERATE_COPY(table<double, double, rhino_scale_curve_kind, double, double, double>(
        {{-6.0, 14.0, rhino_scale_curve_kind_linear, 0.0, 1.5, 24.0},
            {14.0, -6.0, rhino_scale_curve_kind_linear, 0.0, 0.25, 9.0},
            {1.0, 1000.0, rhino_scale_curve_kind_logarithmic, 10.0, 1.0 / 3.0, 10.0},
            {64.0, 4.0, rhino_scale_curve_kind_logarithmic, 10.0, 0.25, 32.0},
            {-10.0, 10.0, rhino_scale_curve_kind_symmetric_logarithmic, 1.0, 0.75, std::sqrt(11.0) - 1.0},
            {0.0, 4.0, rhino_scale_curve_kind_power, 2.0, 0.25, 2.0},
            {0.0, 360.0, rhino_scale_curve_kind_periodic, 360.0, 0.5, 180.0}}));
    CAPTURE(start, end, kind, parameter, fraction);
    const Scale scale{.range = {start, end}, .curve = {.parameter = parameter, .kind = kind, .reserved = 0U}};
    REQUIRE_THAT(scale.fraction_of(expected), Catch::Matchers::WithinAbs(fraction, 1e-12));
    const auto value = scale.value_at(fraction);
    REQUIRE(value.has_value());
    REQUIRE_THAT(*value, Catch::Matchers::WithinRel(expected, 1e-12));
}

TEST_CASE("A collapsed range or logarithm of zero cannot place a value", "[rhino][evaluation]") {
    const auto [start, end, kind] = GENERATE(
        table<double, double, rhino_scale_curve_kind>({{3.0, 3.0, rhino_scale_curve_kind_linear}, {4.0, 4.0, rhino_scale_curve_kind_logarithmic}, {0.0, 10.0, rhino_scale_curve_kind_logarithmic}}));
    CAPTURE(start, end, kind);
    const Scale scale{.range = {start, end}, .curve = {.parameter = 10.0, .kind = kind, .reserved = 0U}};
    REQUIRE_FALSE(scale.value_at(0.25).has_value());
}

TEST_CASE("The viewport chooses the higher contrast of black and white near the sRGB crossover", "[rhino][evaluation]") {
    const auto [red, green, blue, expected] = GENERATE(table<int, int, int, bool>({{117, 117, 117, true}, {118, 118, 118, false}, {255, 0, 0, false}, {0, 0, 255, true}}));
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(test::Top_view{.port = {800, 600}, .pixels_per_unit = 100.0, .eye = 10.0, .depth = {1.0, 100.0}}.bind(viewport));
    CRhinoDisplayPipeline pipeline{viewport};
    pipeline.VP() = viewport.VP();
    pipeline.SetDpiScale(1.0F);
    CDisplayPipelineAttributes attributes;
    attributes.m_eFillMode = FBFM_SOLID_COLOR;
    attributes.m_SolidColor = ON_Color{red, green, blue, 0};
    CDisplayPipelineAttributes* const prior = std::exchange(pipeline.m_pDisplayAttrs, &attributes);
    const auto restore_attrs = boost::scope::make_scope_exit([&] noexcept { pipeline.m_pDisplayAttrs = prior; });
    CAPTURE(red, green, blue);
    const auto view = view_of(pipeline);
    REQUIRE(view.has_value());
    CHECK(view->dark == expected);
}

TEST_CASE("Alternate palettes resolve actual paint values for both list and viewport appearances", "[rhino][evaluation]") {
    const auto [dark, presence, expected] = GENERATE(table<bool, rhino_presence_flags, ON_Color>(
        {{false, rhino_presence_flags_none, ON_Color{17, 35, 55, 127}},
            {true, rhino_presence_flags_dark, ON_Color{17, 35, 55, 127}},
            {true, rhino_presence_flags_none, ON_Color{211, 143, 81, 191}},
            {false, rhino_presence_flags_dark, ON_Color{211, 143, 81, 191}}}));
    rhino_style primary{};
    rhino_style alternate{};
    std::span{primary.states}[rhino_style_state_hover].fill.color.argb = 0x80112337U;
    std::span{alternate.states}[rhino_style_state_hover].fill.color.argb = 0x40D38F51U;
    Rows rows{};
    rows.styles = {rhino_style{}, primary, rhino_style{}, alternate};
    rows.presence = presence;
    rows.alternate = 2U;
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    evaluation.dark = dark;
    const auto look = style_look_of(list, evaluation, 1U, rhino_style_state_hover);
    CAPTURE(magic_enum::enum_flags_name(presence), dark);
    CHECK(look.fill == expected);
}

TEST_CASE("Opacity compounds with the transparency of the underlying paint", "[rhino][evaluation]") {
    const auto opacity = GENERATE(range(-2, 11)) / 8.0;
    const double expected = 255.0 - 128.0 * std::clamp(opacity, 0.0, 1.0);
    const ON_Color color = with_opacity(ON_Color{23, 81, 197, 127}, opacity);
    CAPTURE(opacity);
    const auto channels = std::array{static_cast<double>(color.Red()), static_cast<double>(color.Green()), static_cast<double>(color.Blue()), static_cast<double>(color.Alpha())};
    CHECK_THAT(channels, Catch::Matchers::RangeEquals(std::array{23.0, 81.0, 197.0, expected}, test::Tolerance{1.0}));
    REQUIRE(visible(color) == (opacity > 0.0));
}

TEST_CASE("A drag retains its authored rows and press-time values across live redefinition", "[rhino][evaluation]") {
    Rows rows{};
    rows.operations = {opcode(rhino_operation_kind_component), literal(2.0), opcode(rhino_operation_kind_multiply)};
    rows.components.resize(1U);
    rows.values = {4.0};
    rows.scale = 1.0;
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    list.values = {{.current = 4.0, .initial = 1.0, .requested = 9.0}};
    Evaluation evaluation{};
    evaluation.stack.resize(2U);
    auto base = base_of(list, evaluation);
    const rhino_scalar program = scalar(3U);
    const Reader press{base.snapshot, base.evaluation, 0U};
    Rows replacement = *list.rows;
    replacement.operations[1] = literal(3.0);
    replacement.values = {7.0};
    define(list, std::move(replacement), since);
    CHECK_THAT(evaluate(Reader{list, evaluation, 0U}, program), Catch::Matchers::WithinAbs(21.0, 0.0));
    const auto source = GENERATE(Source::current, Source::initial);
    CHECK_THAT(evaluate(press.at(source), program), Catch::Matchers::WithinAbs(4.0 * 2.0, 0.0));
}

TEST_CASE("A place whose first anchor leaves the view takes the second, and one that fits both keeps the first", "[rhino][evaluation]") {
    const auto [first, second, expected] = GENERATE(table<double, double, bool>({{130.0, 20.0, true}, {80.0, 20.0, false}, {130.0, -40.0, false}}));
    CAPTURE(first, second);
    Rows rows{};
    rows.parts.resize(3U);
    rows.styles.resize(1U);
    rows.operations = {opcode(rhino_operation_kind_taken, 0U, 0U, 1U)};
    rows.parts[2].shown = scalar(1U);
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(*prepared))};
    Evaluation& evaluation = evaluation_for(list, 0U);
    evaluation.revision = 1U;
    View view{};
    view.device = ON_Xform::IdentityTransformation;
    view.port = ON_4iRect{0, 0, 100, 100};
    evaluation.placements[0].frame.origin = ON_3dPoint{first, 50.0, 0.0};
    evaluation.placements[1].frame.origin = ON_3dPoint{second, 50.0, 0.0};
    evaluation.placements[0].frame.ahead = true;
    evaluation.placements[1].frame.ahead = true;
    take(list, evaluation, view);
    CHECK((evaluate(Reader{list, evaluation, 2U}, scalar(1U)) > 0.5) == expected);
}

TEST_CASE("A camera moving slowly across the border and back changes the taken place once", "[rhino][evaluation]") {
    Rows rows{};
    rows.parts.resize(3U);
    rows.styles.resize(1U);
    rows.operations = {opcode(rhino_operation_kind_taken, 0U, 0U, 1U)};
    rows.parts[2].shown = scalar(1U);
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    List list{values::Registration{rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(*prepared))};
    Evaluation& evaluation = evaluation_for(list, 0U);
    evaluation.revision = 1U;
    View view{};
    view.device = ON_Xform::IdentityTransformation;
    view.port = ON_4iRect{0, 0, 100, 100};
    evaluation.placements[0].frame.ahead = true;
    evaluation.placements[1].frame.ahead = true;
    const auto shifts = std::views::indices(102) | std::views::transform([](int step) static { return step <= 60 ? 0.25 * step : 15.0 - (0.25 * (step - 60)); });
    std::vector<bool> taken;
    std::ranges::for_each(shifts, [&](double shift) {
        evaluation.placements[0].frame.origin = ON_3dPoint{90.0 + shift, 50.0, 0.0};
        evaluation.placements[1].frame.origin = ON_3dPoint{10.0 + shift, 50.0, 0.0};
        take(list, evaluation, view);
        taken.push_back(evaluate(Reader{list, evaluation, 2U}, scalar(1U)) > 0.5);
    });
    CHECK_FALSE(taken.front());
    CHECK(taken.back());
    CHECK(std::ranges::count(taken | std::views::adjacent_transform<2>(std::not_equal_to{}), true) == 1);
}

}
