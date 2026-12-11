#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace {

using Catch::Generators::table;
using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using rasm::rhino::scene::base_of;
using rasm::rhino::scene::Candidate;
using rasm::rhino::scene::Clock;
using rasm::rhino::scene::Declutter_scratch;
using rasm::rhino::scene::define;
using rasm::rhino::scene::ease;
using rasm::rhino::scene::empty_view;
using rasm::rhino::scene::evaluate;
using rasm::rhino::scene::Evaluation;
using rasm::rhino::scene::evaluation_for;
using rasm::rhino::scene::format;
using rasm::rhino::scene::fraction_of;
using rasm::rhino::scene::graduation_digits;
using rasm::rhino::scene::Interaction;
using rasm::rhino::scene::key_of;
using rasm::rhino::scene::List;
using rasm::rhino::scene::List_snapshot;
using rasm::rhino::scene::Mark_state;
using rasm::rhino::scene::parse;
using rasm::rhino::scene::Parse_error;
using rasm::rhino::scene::prepare;
using rasm::rhino::scene::prepare_list_parts;
using rasm::rhino::scene::Press;
using rasm::rhino::scene::Reader;
using rasm::rhino::scene::refresh;
using rasm::rhino::scene::resolve_candidates;
using rasm::rhino::scene::Rows;
using rasm::rhino::scene::Source;
using rasm::rhino::scene::state_of;
using rasm::rhino::scene::style_look_of;
using rasm::rhino::scene::tick_label_of;
using rasm::rhino::scene::track;
using rasm::rhino::scene::value_at;
using rasm::rhino::scene::Verdict;
using rasm::rhino::scene::view_of;
using rasm::rhino::scene::viewless;
using rasm::rhino::scene::visible;
using rasm::rhino::scene::with_opacity;
using rasm::test::approx_vec;
using rasm::test::expected_refusal;
using namespace std::chrono_literals;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double pi = std::numbers::pi_v<double>;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr double infinity = std::numeric_limits<double>::infinity();
constexpr auto since = Clock::time_point{10s};
constexpr rasm_rhino_range separator{.first = 0U, .count = 1U};
constexpr rasm_rhino_range minute_separator{.first = 1U, .count = 1U};
constexpr rasm_rhino_range suffix{.first = 2U, .count = 1U};
constexpr rasm_rhino_range unset{.first = 3U, .count = 5U};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto literal = [](double value) { return rasm_rhino_operation{.constant = value, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U}; };

constexpr auto opcode = [](rasm_rhino_operation_kind kind, std::uint32_t component = 0U, std::uint32_t axis = 0U) {
    return rasm_rhino_operation{.constant = 0.0, .component = component, .axis = axis, .kind = kind, .reserved = 0U};
};

constexpr auto scalar = [](std::uint32_t count) { return rasm_rhino_scalar{.constant = 0.0, .program = {.first = 0U, .count = count}}; };

auto make_list(Rows rows) -> List { return List{rasm::rhino::Registration{rasm_rhino_display_callbacks{}}, {}, {}, std::make_shared<const Rows>(std::move(rows))}; }

const auto binary = [](rasm_rhino_operation_kind kind, double left, double right) {
    Rows rows{};
    rows.operations = {literal(left), literal(right), opcode(kind)};
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    evaluation.stack.resize(2U);
    return evaluate(Reader{list, evaluation, 0U}, scalar(3U));
};

const auto split_list = [](std::vector<double> radices, const wchar_t* first, const wchar_t* second, const wchar_t* tail) {
    Rows rows{};
    rows.pieces = std::views::zip(radices, std::array{separator, minute_separator})
                  | std::views::transform([](const auto& row) {
                        const auto [radix, mark] = row;
                        return rasm_rhino_piece{.radix = radix, .separator = mark, .padding = 2, .reserved = 0U};
                    })
                  | std::ranges::to<std::vector>();
    rows.strings = {
        {key_of({}), ON_wString{}},
        {key_of(separator), ON_wString{first}},
        {key_of(minute_separator), ON_wString{second}},
        {key_of(suffix), ON_wString{tail}},
        {key_of(unset), ON_wString{L"unset"}},
    };
    return List_snapshot{.rows = std::make_shared<const Rows>(std::move(rows))};
};

const auto split_format = [](std::uint32_t count, int digits) {
    return rasm_rhino_format{
        .factor = 1.0,
        .items = {},
        .pieces = {.first = 0U, .count = count},
        .suffix = suffix,
        .unset = unset,
        .digits = digits,
        .dimension = 0,
        .kind = rasm_rhino_format_kind_split,
        .angle = static_cast<rasm_rhino_angle_format>(0),
        .reserved = {},
    };
};

const auto text = [](const ON_wString& value) { return std::wstring{static_cast<const wchar_t*>(value)}; };

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Postfix arithmetic preserves operand order and scalar semantics", "[unit][evaluation]") {
    const auto [kind, left, right, expected] = GENERATE(table<rasm_rhino_operation_kind, double, double, double>({
        {rasm_rhino_operation_kind_add, 8.0, -3.0, 5.0},
        {rasm_rhino_operation_kind_subtract, 8.0, 3.0, 5.0},
        {rasm_rhino_operation_kind_multiply, -3.0, 7.0, -21.0},
        {rasm_rhino_operation_kind_divide, 9.0, 4.0, 2.25},
        {rasm_rhino_operation_kind_power, 2.0, 3.0, 8.0},
        {rasm_rhino_operation_kind_power, 16.0, 0.5, 4.0},
        {rasm_rhino_operation_kind_power, -3.0, 3.0, -27.0},
        {rasm_rhino_operation_kind_logarithm, 8.0, 2.0, 3.0},
        {rasm_rhino_operation_kind_logarithm, 0.01, 10.0, -2.0},
        {rasm_rhino_operation_kind_minimum, -3.0, 8.0, -3.0},
        {rasm_rhino_operation_kind_maximum, 8.0, -3.0, 8.0},
        {rasm_rhino_operation_kind_less, 2.0, 5.0, 1.0},
        {rasm_rhino_operation_kind_less, 5.0, 2.0, 0.0},
        {rasm_rhino_operation_kind_less, 2.0, 2.0, 0.0},
        {rasm_rhino_operation_kind_equal, 8.0, 8.0, 1.0},
        {rasm_rhino_operation_kind_equal, 8.0, 3.0, 0.0},
        {rasm_rhino_operation_kind_cosine, 3.0, pi, -3.0},
        {rasm_rhino_operation_kind_cosine, 8.0, pi / 3.0, 4.0},
        {rasm_rhino_operation_kind_sine, 2.5, -pi / 2.0, -2.5},
        {rasm_rhino_operation_kind_sine, 6.0, pi / 6.0, 3.0},
        {rasm_rhino_operation_kind_arctangent, 1.0, 0.0, pi / 2.0},
        {rasm_rhino_operation_kind_arctangent, 0.0, -1.0, pi},
        {rasm_rhino_operation_kind_arctangent, -1.0, 1.0, -pi / 4.0},
    }));
    CAPTURE(kind, left, right);
    REQUIRE_THAT(binary(kind, left, right), WithinAbs(expected, 1e-12));
}

TEST_CASE("Postfix programs preserve nested stack depth and grouping", "[unit][evaluation]") {
    Rows rows{};
    rows.operations = {
        literal(11.0),
        literal(7.0),
        literal(3.0),
        opcode(rasm_rhino_operation_kind_subtract),
        opcode(rasm_rhino_operation_kind_multiply),
        literal(2.0),
        opcode(rasm_rhino_operation_kind_divide),
    };
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    evaluation.stack.resize(3U);
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 0U}, scalar(7U)), WithinAbs(22.0, 1e-12));
}

TEST_CASE("Component, initial and requested opcodes distinguish ghosted values from current values", "[unit][evaluation]") {
    const auto [kind, source, expected] = GENERATE(table<rasm_rhino_operation_kind, Source, double>({
        {rasm_rhino_operation_kind_component, Source::current, 13.0},
        {rasm_rhino_operation_kind_component, Source::initial, 5.0},
        {rasm_rhino_operation_kind_initial, Source::current, 5.0},
        {rasm_rhino_operation_kind_initial, Source::initial, 5.0},
        {rasm_rhino_operation_kind_requested, Source::current, -8.0},
        {rasm_rhino_operation_kind_requested, Source::initial, -8.0},
    }));
    Rows rows{};
    rows.operations = {opcode(kind, 1U)};
    auto list = make_list(std::move(rows));
    list.values = {{.current = 42.0}, {.current = 13.0, .initial = 5.0, .requested = -8.0}};
    Evaluation evaluation{};
    evaluation.stack.resize(1U);
    CAPTURE(kind, source);
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 0U, source}, scalar(1U)), WithinAbs(expected, 0.0));
}

TEST_CASE("Modifier queries require every requested bit and reject an empty mask", "[unit][evaluation]") {
    const auto [held, mask, expected] = GENERATE(table<std::uint32_t, std::uint32_t, double>({
        {0b1011U, 0b0011U, 1.0},
        {0b0011U, 0b0011U, 1.0},
        {0b0001U, 0b0011U, 0.0},
        {0b1000U, 0b0011U, 0.0},
        {0U, 0b0011U, 0.0},
        {0b1011U, 0U, 0.0},
        {0U, 0U, 0.0},
    }));
    Rows rows{};
    rows.operations = {opcode(rasm_rhino_operation_kind_modifier, mask)};
    auto list = make_list(std::move(rows));
    list.interaction.modifiers = held;
    Evaluation evaluation{};
    evaluation.stack.resize(1U);
    CAPTURE(held, mask);
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 0U}, scalar(1U)), WithinAbs(expected, 0.0));
}

TEST_CASE("Placed coordinates are relative to the reading part while state and point size are uniforms", "[unit][evaluation]") {
    const auto [operation, component, axis, expected] = GENERATE(table<rasm_rhino_operation_kind, std::uint32_t, std::uint32_t, double>({
        {rasm_rhino_operation_kind_placed, 1U, 0U, 3.0},
        {rasm_rhino_operation_kind_placed, 1U, 1U, 14.0},
        {rasm_rhino_operation_kind_placed, 1U, 2U, -7.0},
        {rasm_rhino_operation_kind_state, 1U, 0U, static_cast<double>(rasm_rhino_style_state_selected)},
        {rasm_rhino_operation_kind_point_size, 0U, 0U, 6.5},
    }));
    Rows rows{};
    rows.operations = {opcode(operation, component, axis)};
    rows.parts.resize(2U);
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    evaluation.stack.resize(1U);
    evaluation.placements.resize(2U);
    evaluation.placements[0].inverse = ON_Xform::TranslationTransformation(-2.0, 4.0, -3.0);
    evaluation.placements[1].origin = ON_3dPoint{5.0, 10.0, -4.0};
    evaluation.placements[1].state = rasm_rhino_style_state_selected;
    evaluation.point_size = 6.5;
    CAPTURE(operation, component, axis);
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 0U}, scalar(1U)), WithinAbs(expected, 1e-12));
}

TEST_CASE("Screen parts convert model anchors through the screen and cell coordinate spaces", "[unit][evaluation]") {
    const auto [axis, expected] = GENERATE(table<std::uint32_t, double>({{0U, 2.0}, {1U, 11.0}, {2U, 5.0}}));
    Rows rows{};
    rows.parts.resize(2U);
    rows.parts[0].frame_kind = rasm_rhino_frame_kind_screen;
    rows.parts[1].frame_kind = rasm_rhino_frame_kind_model;
    rows.operations = {opcode(rasm_rhino_operation_kind_placed, 1U, axis)};
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    evaluation.stack.resize(1U);
    evaluation.placements.resize(2U);
    evaluation.placements[0].inverse = ON_Xform::TranslationTransformation(-3.0, 1.0, 0.0);
    evaluation.placements[1].origin = ON_3dPoint{3.0, 4.0, 5.0};
    evaluation.screen = ON_Xform::DiagonalTransformation(2.0, 3.0, 1.0);
    evaluation.cell_inverses = {ON_Xform::TranslationTransformation(-1.0, -2.0, 0.0)};
    CAPTURE(axis);
    CHECK_THAT(evaluate(Reader{list, evaluation, 0U}, scalar(1U)), WithinAbs(expected, 1e-12));
}

TEST_CASE("Relative placement programs are not shared between parts with different origins", "[unit][evaluation]") {
    const auto program = scalar(1U);
    Rows rows{};
    rows.parts.resize(3U);
    rows.styles.resize(1U);
    rows.operations = {opcode(rasm_rhino_operation_kind_placed, 2U, 0U)};
    rows.scalars = {program};
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    auto list = make_list(std::move(*prepared));
    Evaluation& evaluation = evaluation_for(list, 0U);
    evaluation.revision = 1U;
    evaluation.placements[0].inverse = ON_Xform::TranslationTransformation(-2.0, 0.0, 0.0);
    evaluation.placements[1].inverse = ON_Xform::TranslationTransformation(-7.0, 0.0, 0.0);
    evaluation.placements[2].origin = ON_3dPoint{10.0, 0.0, 0.0};
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 0U}, program), WithinAbs(8.0, 0.0));
    REQUIRE_THAT(evaluate(Reader{list, evaluation, 1U}, program), WithinAbs(3.0, 0.0));
}

TEST_CASE("A changed list revision invalidates cached component expressions but ghost reads do not poison them", "[unit][evaluation]") {
    const auto program = scalar(3U);
    Rows rows{};
    rows.components.resize(1U);
    rows.operations = {opcode(rasm_rhino_operation_kind_component), literal(3.0), opcode(rasm_rhino_operation_kind_multiply)};
    rows.scalars = {program};
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    auto list = make_list(std::move(*prepared));
    list.values = {{.current = 4.0, .initial = 2.0, .requested = 4.0}};
    Evaluation& evaluation = prepare(list, empty_view(), since);
    const Reader reader{list, evaluation, 0U};
    REQUIRE_THAT(evaluate(reader, program), WithinAbs(12.0, 0.0));
    REQUIRE_THAT(evaluate(reader.at(Source::initial), program), WithinAbs(6.0, 0.0));
    REQUIRE_THAT(evaluate(reader, program), WithinAbs(12.0, 0.0));
    track(list, 0U, 7.0, 11.0);
    refresh(list, evaluation, empty_view(), since);
    REQUIRE_THAT(evaluate(reader, program), WithinAbs(21.0, 0.0));
    REQUIRE_THAT(evaluate(reader.at(Source::initial), program), WithinAbs(6.0, 0.0));
}

TEST_CASE("Cubic timing follows parametric Bezier landmarks instead of interpolating linearly in elapsed time", "[unit][evaluation]") {
    const auto [transition, elapsed, expected] = GENERATE(table<rasm_rhino_transition, std::chrono::milliseconds, double>({
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0}, -100ms, 10.0},
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0}, 0ms, 10.0},
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0}, 250ms, 15.0},
        {{.seconds = 1.0, .x1 = 0.42, .y1 = 0.0, .x2 = 0.58, .y2 = 1.0}, 500ms, 20.0},
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 1.0, .x2 = 0.0, .y2 = 1.0}, 125ms, 27.5},
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 2.0, .x2 = 0.0, .y2 = 2.0}, 125ms, 42.5},
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0}, 1000ms, 30.0},
        {{.seconds = 1.0, .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0}, 1500ms, 30.0},
        {{}, 0ms, 30.0},
    }));
    Rows rows{};
    rows.scale = 1.0;
    auto list = make_list(std::move(rows));
    list.values = {{.current = 10.0, .initial = 10.0, .requested = 10.0}};
    REQUIRE(ease(list, 0U, std::array{30.0}, transition, since).has_value());
    const auto& _ = viewless(list, since + elapsed);
    CAPTURE(transition.seconds, transition.x1, transition.y1, transition.x2, transition.y2, elapsed.count());
    REQUIRE_THAT(list.values.front().current, WithinAbs(expected, 1e-10));
}

TEST_CASE("Gradient paint clamps at endpoints and interpolates between authored stops", "[unit][evaluation]") {
    const auto [start, end, at, red, blue] = GENERATE(table<double, double, double, double, double>({
        {2.0, 6.0, -2.0, 255.0, 0.0},
        {2.0, 6.0, 2.0, 255.0, 0.0},
        {2.0, 6.0, 3.0, 191.25, 63.75},
        {2.0, 6.0, 5.0, 63.75, 191.25},
        {2.0, 6.0, 6.0, 0.0, 255.0},
        {2.0, 6.0, 10.0, 0.0, 255.0},
        {0.5, 0.5, 0.5, 255.0, 0.0},
        {0.5, 0.5, 0.500001, 0.0, 255.0},
    }));
    rasm_rhino_style style{};
    std::span{style.states}[rasm_rhino_style_state_idle].fill = {
        .at = {.constant = at, .program = {}},
        .stops = {.first = 0U, .count = 2U},
        .color_components = {},
        .color = {.argb = 0xFF00FF00U},
        .reserved = 0U,
    };
    Rows rows{};
    rows.stops = {
        {.position = {.constant = start, .program = {}}, .color_components = {}, .color = {.argb = 0xFFFF0000U}, .reserved = 0U},
        {.position = {.constant = end, .program = {}}, .color_components = {}, .color = {.argb = 0xFF0000FFU}, .reserved = 0U},
    };
    rows.styles = {style};
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    const auto fill = style_look_of(list, evaluation, 0U, rasm_rhino_style_state_idle).fill;
    CAPTURE(start, end, at);
    const auto channels = std::array{static_cast<double>(fill.Red()), static_cast<double>(fill.Green()), static_cast<double>(fill.Blue()), static_cast<double>(fill.Alpha())};
    CHECK_THAT(channels, approx_vec(std::array{red, 0.0, blue, 0.0}, 1.0, 0.0));
}

TEST_CASE("HSVA paint overrides the fallback color and maps opacity to Rhino transparency", "[unit][evaluation]") {
    const auto [alpha, transparency] = GENERATE(table<double, double>({{-0.5, 255.0}, {0.0, 255.0}, {0.25, 191.25}, {1.0, 0.0}, {1.5, 0.0}}));
    rasm_rhino_style style{};
    std::span{style.states}[rasm_rhino_style_state_idle].fill = {
        .at = {},
        .stops = {},
        .color_components = {.first = 0U, .count = 4U},
        .color = {.argb = 0xFFFF0000U},
        .reserved = 0U,
    };
    Rows rows{};
    rows.scalars = {
        {.constant = (2.0 * pi) / 3.0, .program = {}},
        {.constant = 1.0, .program = {}},
        {.constant = 0.5, .program = {}},
        {.constant = alpha, .program = {}},
    };
    rows.styles = {style};
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    const auto color = style_look_of(list, evaluation, 0U, rasm_rhino_style_state_idle).fill;
    CAPTURE(alpha);
    const auto channels = std::array{static_cast<double>(color.Red()), static_cast<double>(color.Green()), static_cast<double>(color.Blue()), static_cast<double>(color.Alpha())};
    CHECK_THAT(channels, approx_vec(std::array{0.0, 127.5, 0.0, transparency}, 1.0, 0.0));
}

TEST_CASE("Group interaction propagates to sibling parts with disabled, faulted, pressed, selected and hover precedence", "[unit][evaluation]") {
    const auto [presence, flags, marked, press, hovered, expected] =
        GENERATE(table<rasm_rhino_presence_flags, rasm_rhino_part_flags, Mark_state, std::optional<Press>, std::optional<std::uint32_t>, rasm_rhino_style_state>({
            {rasm_rhino_presence_flags_disabled, rasm_rhino_part_flags_none, {.selected = true}, Press{0U, true}, 0U, rasm_rhino_style_state_disabled},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_disabled, {.selected = true}, Press{0U, true}, 0U, rasm_rhino_style_state_disabled},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {.selected = true, .locked = true}, Press{0U, true}, 0U, rasm_rhino_style_state_disabled},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {.selected = true}, Press{0U, true}, 0U, rasm_rhino_style_state_faulted},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {.selected = true}, Press{0U, false}, 0U, rasm_rhino_style_state_pressed},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {.selected = true}, std::nullopt, 0U, rasm_rhino_style_state_selected},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {}, std::nullopt, 0U, rasm_rhino_style_state_hover},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {}, Press{2U, true}, 2U, rasm_rhino_style_state_idle},
            {rasm_rhino_presence_flags_none, rasm_rhino_part_flags_none, {}, std::nullopt, std::nullopt, rasm_rhino_style_state_idle},
        }));
    Rows rows{};
    rows.parts.resize(3U);
    rows.parts[0].flags = flags;
    rows.parts[2].group = 2U;
    rows.facts.resize(3U);
    rows.presence = presence;
    auto list = make_list(std::move(rows));
    list.marked = {marked, {}, {}};
    CAPTURE(presence, flags, marked.selected, marked.locked, press.has_value(), hovered, expected);
    REQUIRE(state_of(list, 1U, Interaction{.hovered = hovered, .pressed = press}) == expected);
}

TEST_CASE("A choose input selects its matching value and propagates selection to its group", "[unit][evaluation]") {
    const auto [current, expected] = GENERATE(table<double, rasm_rhino_style_state>({{2.0, rasm_rhino_style_state_selected}, {3.0, rasm_rhino_style_state_idle}}));
    Rows rows{};
    rows.parts.resize(2U);
    rows.parts[0].input.choice = 2.0;
    rows.parts[0].input.kind = rasm_rhino_input_kind_choose;
    rows.facts.resize(2U);
    auto list = make_list(std::move(rows));
    list.values = {{.current = current}};
    list.marked.resize(2U);
    CAPTURE(current);
    REQUIRE(state_of(list, 1U, {}) == expected);
}

TEST_CASE("Linear and logarithmic ranges map physical landmarks to fractions and back", "[unit][evaluation]") {
    const auto [start, end, logarithmic, fraction, expected] = GENERATE(table<double, double, bool, double, double>({
        {-6.0, 14.0, false, 0.25, -1.0},
        {-6.0, 14.0, false, 1.5, 24.0},
        {14.0, -6.0, false, 0.25, 9.0},
        {1.0, 1000.0, true, 1.0 / 3.0, 10.0},
        {4.0, 64.0, true, 0.5, 16.0},
        {64.0, 4.0, true, 0.25, 32.0},
    }));
    CAPTURE(start, end, logarithmic, fraction);
    const ON_Interval range{start, end};
    REQUIRE_THAT(fraction_of(range, logarithmic, expected), WithinAbs(fraction, 1e-12));
    const auto value = value_at(range, logarithmic, fraction);
    REQUIRE(value.has_value());
    REQUIRE_THAT(*value, WithinRel(expected, 1e-12));
}

TEST_CASE("Zero-width and nonfinite logarithmic ranges cannot yield a mapped value", "[unit][evaluation]") {
    const auto [start, end, logarithmic] = GENERATE(table<double, double, bool>({{3.0, 3.0, false}, {4.0, 4.0, true}, {0.0, 10.0, true}, {-3.0, 10.0, true}}));
    CAPTURE(start, end, logarithmic);
    REQUIRE_FALSE(value_at(ON_Interval{start, end}, logarithmic, 0.25).has_value());
}

TEST_CASE("Viewport background classification uses WCAG relative luminance across sRGB transfer and contrast boundaries", "[host][evaluation]") {
    const auto [red, green, blue, expected] = GENERATE(table<int, int, int, bool>({
        {0, 0, 0, true},
        {255, 255, 255, false},
        {117, 117, 117, true},
        {118, 118, 118, false},
        {255, 0, 0, false},
        {0, 255, 0, false},
        {0, 0, 255, true},
        {56, 134, 10, true},
        {0, 137, 10, false},
        {214, 11, 182, false},
    }));
    ON_Viewport projection;
    projection.SetProjection(ON::parallel_view);
    REQUIRE(projection.SetCameraLocation(ON_3dPoint{0.0, 0.0, 10.0}));
    REQUIRE(projection.SetCameraDirection(-ON_3dVector::ZAxis));
    REQUIRE(projection.SetCameraUp(ON_3dVector::YAxis));
    REQUIRE(projection.SetFrustum(-4.0, 4.0, -3.0, 3.0, 1.0, 100.0));
    REQUIRE(projection.SetScreenPort(0, 800, 600, 0, 0, 1));
    CRhinoViewport viewport;
    REQUIRE(viewport.SetVP(projection, false, false));
    CRhinoDisplayPipeline pipeline{viewport};
    pipeline.VP() = projection;
    pipeline.SetDpiScale(1.0F);
    CDisplayPipelineAttributes attributes;
    attributes.m_eFillMode = FBFM_SOLID_COLOR;
    attributes.m_SolidColor = ON_Color{red, green, blue, 0};
    CDisplayPipelineAttributes* const prior = std::exchange(pipeline.m_pDisplayAttrs, &attributes);
    const auto restore_attrs = boost::scope::make_scope_exit([&] noexcept { pipeline.m_pDisplayAttrs = prior; });
    CAPTURE(red, green, blue);
    REQUIRE(pipeline.GetRhinoVP() != nullptr);
    REQUIRE(pipeline.DisplayAttrs() != nullptr);
    REQUIRE(pipeline.VP().IsValid());
    const auto view = view_of(pipeline);
    REQUIRE(view.has_value());
    REQUIRE(view->dark == expected);
}

TEST_CASE("Alternate palettes resolve actual paint values for both list and viewport appearances", "[unit][evaluation]") {
    const auto [presence, dark, expected] = GENERATE(table<rasm_rhino_presence_flags, bool, int>({
        {rasm_rhino_presence_flags_none, false, 17},
        {rasm_rhino_presence_flags_none, true, 211},
        {rasm_rhino_presence_flags_dark, true, 17},
        {rasm_rhino_presence_flags_dark, false, 211},
    }));
    rasm_rhino_style primary{};
    rasm_rhino_style alternate{};
    std::span{primary.states}[rasm_rhino_style_state_hover].fill.color.argb = 0x80112337U;
    std::span{alternate.states}[rasm_rhino_style_state_hover].fill.color.argb = 0x40D38F51U;
    Rows rows{};
    rows.styles = {rasm_rhino_style{}, primary, rasm_rhino_style{}, alternate};
    rows.presence = presence;
    rows.alternate = 2U;
    const auto list = make_list(std::move(rows));
    Evaluation evaluation{};
    evaluation.dark = dark;
    const auto look = style_look_of(list, evaluation, 1U, rasm_rhino_style_state_hover);
    CAPTURE(presence, dark);
    REQUIRE(look.fill.Red() == expected);
}

TEST_CASE("Additional opacity multiplies rather than replaces the existing opacity", "[unit][evaluation]") {
    const auto [opacity, expected] = GENERATE(table<double, double>({{-0.5, 255.0}, {0.0, 255.0}, {0.25, 223.0}, {0.5, 191.0}, {1.0, 127.0}, {1.5, 127.0}}));
    const ON_Color color = with_opacity(ON_Color{23, 81, 197, 127}, opacity);
    CAPTURE(opacity);
    const auto channels = std::array{static_cast<double>(color.Red()), static_cast<double>(color.Green()), static_cast<double>(color.Blue()), static_cast<double>(color.Alpha())};
    CHECK_THAT(channels, approx_vec(std::array{23.0, 81.0, 197.0, expected}, 1.0, 0.0));
    REQUIRE(visible(color) == (opacity > 0.0));
}

TEST_CASE("Split formatting rounds before splitting, preserves signs and respects the authored radix", "[unit][format]") {
    const auto [radices, delimiter, inner, tail, digits, value, expected] = GENERATE(table<std::vector<double>, const wchar_t*, const wchar_t*, const wchar_t*, int, double, const wchar_t*>({
        {{60.0, 60.0}, L":", L":", L"", 1, 3723.4, L"1:02:03.4"},
        {{60.0, 60.0}, L":", L":", L"", 1, -3723.4, L"-1:02:03.4"},
        {{60.0, 60.0}, L":", L":", L"", 1, 3599.999, L"1:00:00.0"},
        {{60.0, 60.0}, L":", L":", L"", 1, 59.999, L"0:01:00.0"},
        {{60.0, 60.0}, L":", L":", L"", 1, -30.0, L"-0:00:30.0"},
        {{60.0, 60.0}, L":", L":", L"", 1, -0.0001, L"0:00:00.0"},
        {{60.0, 60.0}, L"°", L"′", L"″", 1, 3661.5, L"1°01′01.5″"},
        {{12.0}, L"'", L"", L"\"", 2, 29.375, L"2'05.38\""},
        {{12.0}, L"'", L"", L"\"", 2, 23.999, L"2'00.00\""},
        {{12.0}, L"'", L"", L"\"", 1, -5.25, L"-0'05.3\""},
    }));
    const auto list = split_list(radices, delimiter, inner, tail);
    CAPTURE(radices, value, digits);
    CHECK(text(format(list, split_format(static_cast<std::uint32_t>(radices.size()), digits), value, std::nullopt)) == expected);
}

TEST_CASE("Invalid split measurements display the designated unset value", "[unit][format]") {
    const auto value = GENERATE(nan, infinity, -infinity, ON_UNSET_VALUE, 1e308);
    const auto list = split_list({60.0}, L":", L"", L"");
    CAPTURE(value);
    CHECK(text(format(list, split_format(1U, 1), value, std::nullopt)) == L"unset");
}

TEST_CASE("Split parsing reconstructs signed physical measures from independent written examples", "[host][format]") {
    const auto [radices, delimiter, inner, tail, written, expected] = GENERATE(table<std::vector<double>, const wchar_t*, const wchar_t*, const wchar_t*, const wchar_t*, double>({
        {{60.0, 60.0}, L":", L":", L"", L"1:02:03.4", 3723.4},
        {{60.0, 60.0}, L":", L":", L"", L"-0:00:30.0", -30.0},
        {{60.0, 60.0}, L":", L":", L"", L"-1:02:03.4", -3723.4},
        {{60.0, 60.0}, L":", L":", L"", L"123.5", 123.5},
        {{60.0}, L":", L"", L"", L"-0:30", -30.0},
        {{60.0}, L":", L"", L"", L"1:00.0", 60.0},
        {{60.0, 60.0}, L"°", L"′", L"″", L"-1°01′01.5″", -3661.5},
        {{12.0}, L"'", L"", L"\"", L"2'05.38\"", 29.38},
    }));
    const auto list = split_list(radices, delimiter, inner, tail);
    CAPTURE(radices, written);
    const auto parsed = parse(list, split_format(static_cast<std::uint32_t>(radices.size()), 1), ON_wString{written}, std::nullopt);
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, WithinAbs(expected, 1e-10));
}

TEST_CASE("Split parsing refuses negative subparts, malformed numbers and overflow", "[host][format]") {
    const auto [radix, written] = GENERATE(table<double, const wchar_t*>({
        {60.0, L"1:-30"},
        {60.0, L"1:abc"},
        {60.0, L"1:NaN"},
        {60.0, L"1:Inf"},
        {1e308, L"2:30"},
    }));
    const auto list = split_list({radix}, L":", L"", L"");
    CAPTURE(radix, written);
    CHECK_THAT(parse(list, split_format(1U, 1), ON_wString{written}, std::nullopt), expected_refusal(Parse_error::invalid));
}

TEST_CASE("Number parsing reverses display factor and rejects overflow and division by zero", "[host][format]") {
    const auto list = split_list({}, L"", L"", L"%");
    const rasm_rhino_format shown{
        .factor = 100.0,
        .items = {},
        .pieces = {},
        .suffix = suffix,
        .unset = unset,
        .digits = 1,
        .dimension = 0,
        .kind = rasm_rhino_format_kind_number,
        .angle = static_cast<rasm_rhino_angle_format>(0),
        .reserved = {},
    };
    const auto rendered = format(list, shown, 0.125, std::nullopt);
    REQUIRE(text(rendered) == L"12.5%");
    const auto parsed = parse(list, shown, ON_wString{L"12.5%"}, std::nullopt);
    REQUIRE(parsed.has_value());
    REQUIRE_THAT(*parsed, WithinAbs(0.125, 1e-12));
    CHECK_THAT(parse(list, shown, ON_wString{L"7/0%"}, std::nullopt), expected_refusal(Parse_error::divide_by_zero));
    auto tiny = shown;
    tiny.factor = 1e-300;
    CHECK_THAT(parse(list, tiny, ON_wString{L"10000000000%"}, std::nullopt), expected_refusal(Parse_error::invalid));
}

TEST_CASE("Regular graduations derive decimal precision from their physical step", "[unit][format]") {
    const auto [step, value, expected] = GENERATE(table<double, double, const wchar_t*>({{2.0, 8.0, L"8"}, {0.25, 1.5, L"1.50"}, {0.125, 1.25, L"1.250"}, {0.01, -0.03, L"-0.03"}}));
    Rows rows{};
    rows.formats = {
        {
            .factor = 1.0,
            .items = {},
            .pieces = {},
            .suffix = {},
            .unset = {},
            .digits = -1,
            .dimension = 0,
            .kind = rasm_rhino_format_kind_number,
            .angle = static_cast<rasm_rhino_angle_format>(0),
            .reserved = {},
        },
    };
    rows.strings = {{key_of({}), ON_wString{}}};
    const auto list = make_list(std::move(rows));
    CAPTURE(step, value);
    REQUIRE(text(tick_label_of(list, {step, {}, 0U, 0U}, value, 0.0, std::nullopt)) == expected);
}

TEST_CASE("Sexagesimal tick precision follows degree, minute and second graduations", "[unit][format]") {
    const auto [units, value, resolution] = GENERATE(table<double, double, int>({
        {1.0, 15.0, 0},
        {1.0 / 60.0, 15.0 + (7.0 / 60.0), 1},
        {1.0 / 3600.0, 15.0 + (7.0 / 60.0) + (29.0 / 3600.0), 2},
        {0.1 / 3600.0, 15.0 + (7.0 / 60.0) + (29.3 / 3600.0), 3},
    }));
    Rows rows{};
    rows.formats = {
        {
            .factor = 1.0,
            .items = {},
            .pieces = {},
            .suffix = {},
            .unset = {},
            .digits = -1,
            .dimension = 0,
            .kind = rasm_rhino_format_kind_angle,
            .angle = static_cast<rasm_rhino_angle_format>(ON_DimStyle::angle_format::DegMinSec),
            .reserved = {},
        },
    };
    rows.strings = {{key_of({}), ON_wString{}}};
    const auto list = make_list(std::move(rows));
    ON_DimStyle dimstyle{ON_DimStyle::Default};
    dimstyle.SetAngleFormat(ON_DimStyle::angle_format::DegMinSec);
    dimstyle.SetAngleResolution(resolution);
    ON_wString expected;
    REQUIRE(ON_TextContent::FormatAngleMeasurement(value * pi / 180.0, &dimstyle, nullptr, expected));
    CAPTURE(units, value, resolution);
    REQUIRE(text(tick_label_of(list, {units * pi / 180.0, {}, 0U, 0U}, value * pi / 180.0, 0.0, std::nullopt)) == text(expected));
}

TEST_CASE("Fractional-inch graduations select binary rather than decimal precision", "[unit][format]") {
    const auto [step, precision] = GENERATE(table<double, int>({{1.0 / 8.0, 3}, {1.0 / 64.0, 6}, {0.2, 6}}));
    const rasm_rhino_format shown{
        .factor = 1.0,
        .items = {},
        .pieces = {},
        .suffix = {},
        .unset = {},
        .digits = -1,
        .dimension = 1,
        .kind = rasm_rhino_format_kind_length,
        .angle = static_cast<rasm_rhino_angle_format>(0),
        .reserved = {},
    };
    CAPTURE(step, precision);
    REQUIRE(graduation_digits(shown, {step, {}, 0U, 0U}, ON::OBSOLETE_DistanceDisplayMode::Fractional) == precision);
}

TEST_CASE("Regular item graduations wrap negative and positive indices; explicit marks do not", "[unit][format]") {
    const auto [marks, index, expected] = GENERATE(table<rasm_rhino_range, double, const wchar_t*>({
        {{}, -7.0, L"blue"},
        {{}, -1.0, L"blue"},
        {{}, -3.0, L"red"},
        {{}, 4.0, L"green"},
        {{.first = 0U, .count = 1U}, -1.0, L"unset"},
        {{.first = 0U, .count = 1U}, 1.0, L"green"},
    }));
    constexpr rasm_rhino_range red{.first = 8U, .count = 3U};
    constexpr rasm_rhino_range green{.first = 11U, .count = 5U};
    constexpr rasm_rhino_range blue{.first = 16U, .count = 4U};
    Rows rows{};
    rows.formats = {
        {
            .factor = 1.0,
            .items = {.first = 0U, .count = 3U},
            .pieces = {},
            .suffix = {},
            .unset = unset,
            .digits = -1,
            .dimension = 0,
            .kind = rasm_rhino_format_kind_item,
            .angle = static_cast<rasm_rhino_angle_format>(0),
            .reserved = {},
        },
    };
    rows.scalars = {{.constant = 1.0, .program = {}}};
    rows.texts = {red, green, blue};
    rows.strings = {{key_of({}), ON_wString{}}, {key_of(red), ON_wString{L"red"}}, {key_of(green), ON_wString{L"green"}}, {key_of(blue), ON_wString{L"blue"}}, {key_of(unset), ON_wString{L"unset"}}};
    const auto list = make_list(std::move(rows));
    CAPTURE(index, marks.count);
    REQUIRE(text(tick_label_of(list, {1.0, marks, 0U, 0U}, 912.0, index, std::nullopt)) == expected);
}

TEST_CASE("Item formats round-trip labels case-insensitively rather than interpreting them as numeric indices", "[host][format]") {
    constexpr rasm_rhino_range brass{.first = 0U, .count = 5U};
    constexpr rasm_rhino_range copper{.first = 5U, .count = 6U};
    const rasm_rhino_format shown{
        .factor = 1.0,
        .items = {.first = 0U, .count = 2U},
        .pieces = {},
        .suffix = {},
        .unset = unset,
        .digits = 0,
        .dimension = 0,
        .kind = rasm_rhino_format_kind_item,
        .angle = static_cast<rasm_rhino_angle_format>(0),
        .reserved = {},
    };
    Rows rows{};
    rows.texts = {brass, copper};
    rows.strings = {{key_of({}), ON_wString{}}, {key_of(brass), ON_wString{L"Brass"}}, {key_of(copper), ON_wString{L"Copper"}}, {key_of(unset), ON_wString{L"unset"}}};
    const auto list = make_list(std::move(rows));
    REQUIRE(text(format(list, shown, 1.0, std::nullopt)) == L"Copper");
    REQUIRE(text(format(list, shown, 2.0, std::nullopt)) == L"unset");
    const auto parsed = parse(list, shown, ON_wString{L"cOpPeR"}, std::nullopt);
    REQUIRE(parsed.has_value());
    REQUIRE_THAT(*parsed, WithinAbs(1.0, 0.0));
    CHECK_THAT(parse(list, shown, ON_wString{L"1"}, std::nullopt), expected_refusal(Parse_error::invalid));
}

TEST_CASE("A drag retains its authored rows and press-time values across live redefinition", "[unit][evaluation]") {
    Rows rows{};
    rows.operations = {opcode(rasm_rhino_operation_kind_component), literal(2.0), opcode(rasm_rhino_operation_kind_multiply)};
    rows.components.resize(1U);
    rows.values = {4.0};
    rows.scale = 1.0;
    auto list = make_list(std::move(rows));
    list.values = {{.current = 4.0, .initial = 1.0, .requested = 9.0}};
    Evaluation evaluation{};
    evaluation.stack.resize(2U);
    const auto original_rows = list.rows;
    auto base = base_of(list, evaluation);
    REQUIRE(base.snapshot.rows == original_rows);
    const rasm_rhino_scalar program = scalar(3U);
    const Reader press{base.snapshot, base.evaluation, 0U};
    CHECK_THAT(evaluate(press, program), WithinAbs(8.0, 0.0));
    CHECK_THAT(evaluate(press.at(Source::initial), program), WithinAbs(8.0, 0.0));

    Rows replacement = *original_rows;
    replacement.operations[1] = literal(3.0);
    replacement.values = {7.0};
    define(list, std::move(replacement));
    REQUIRE(list.rows != original_rows);
    CHECK_THAT(evaluate(Reader{list, evaluation, 0U}, program), WithinAbs(21.0, 0.0));
    CHECK_THAT(evaluate(press, program), WithinAbs(8.0, 0.0));
}

TEST_CASE("Spatial label arbitration agrees with a stable pairwise oracle across cell seams and epoch wrap", "[unit][display]") {
    const auto candidate = [](double px, double py, double width, std::int32_t priority, Verdict verdict = Verdict::pending) {
        return Candidate{.anchor = {.at = ON_2dPoint{px, py}, .box = ON_BoundingBox{ON_3dPoint{px, py, 0.0}, ON_3dPoint{px + width, py + width, 0.0}}}, .priority = priority, .verdict = verdict};
    };
    const std::array original{
        candidate(-135.0, -1.0, 12.0, 4),
        candidate(-130.0, -1.0, 12.0, 4),
        candidate(-118.0, 3.0, 20.0, 2),
        candidate(127.0, 127.0, 2.0, 3),
        candidate(128.0, 128.0, 4.0, 5),
        candidate(1'000.0, 1'000.0, 1'500.0, 4),
        candidate(2'300.0, 2'300.0, 20.0, 3),
        candidate(-30.0, 1.0, 16.0, 0, Verdict::accepted),
        candidate(-25.0, 5.0, 5.0, 100),
        candidate(274'877'906'048.0, 3.0, 2.0, 5),
        candidate(274'877'906'049.0, 4.0, 2.0, 4),
        candidate(500.0, 500.0, 4.0, -1, Verdict::refused),
    };
    auto expected = original;
    auto ordered = std::views::indices(expected.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(ordered, {}, [&](std::size_t index) { return -static_cast<std::int64_t>(expected[index].priority); });
    for (const std::size_t index : ordered) {
        Candidate& current = expected[index];
        if (current.verdict == Verdict::pending) {
            const bool overlaps = std::ranges::any_of(expected, [&](const Candidate& other) { return other.verdict == Verdict::accepted && !other.anchor.box.IsDisjoint(current.anchor.box); });
            current.verdict = overlaps ? Verdict::refused : Verdict::accepted;
        }
    }
    Declutter_scratch scratch{};
    scratch.epoch = std::numeric_limits<std::uint32_t>::max() - 1U;
    for (const auto pass : std::views::indices(3U)) {
        auto actual = original;
        scratch.board.assign(actual.begin(), actual.end());
        REQUIRE(resolve_candidates(scratch));
        CAPTURE(pass);
        REQUIRE(std::ranges::equal(actual, expected, {}, &Candidate::verdict, &Candidate::verdict));
        scratch.board.clear();
    }
}

}
