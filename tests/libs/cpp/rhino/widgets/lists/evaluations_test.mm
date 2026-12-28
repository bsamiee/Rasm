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
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/registrations.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hpp"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/motions.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scalars.hpp"
#include "rhino_host/evaluated_list.hpp"
#include "rhino_host/top_view.hpp"
#include "testing/string_makers.hpp"
#include "testing/tolerance.hpp"

namespace rhino::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto since = Clock::time_point{std::chrono::seconds{10}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto channels(const ON_Color& color) -> std::array<double, 4> {
    return {static_cast<double>(color.Red()), static_cast<double>(color.Green()), static_cast<double>(color.Blue()), static_cast<double>(color.Alpha())};
}

auto fill_of(Rows rows, std::uint32_t style = 0U, rhino_style_state state = rhino_style_state_idle, bool dark = false) -> ON_Color {
    const List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    Evaluation evaluation{};
    evaluation.dark = dark;
    return resolved_style_of(list, evaluation, style, state).fill;
}

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto opcode = [](rhino_operation_kind kind, std::uint32_t component = 0U, std::uint32_t second = 0U, double constant = 0.0) static {
    return rhino_operation{.constant = constant, .component = component, .kind = kind, .second = second};
};

constexpr auto literal = std::bind_front(opcode, rhino_operation_kind_constant, 0U, 0U);

auto install(List& list, Rows rows) -> void {
    rows.styles.resize(1U);
    rows.scale = 1.0;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());
    define(list, std::move(*prepared), since);
}

struct Expression {
    List list{values::Registration{test::display_callbacks}, {}, {}, std::make_shared<const Rows>()};
    rhino_scalar result{};

    explicit Expression(std::vector<rhino_operation> operations, std::vector<double> inputs = {}, std::size_t parts = 0U) {
        result.program.count = static_cast<std::uint32_t>(operations.size());
        Rows rows{};
        rows.operations = std::move(operations);
        rows.scalars = {result};
        rows.components.resize(inputs.size());
        rows.values = std::move(inputs);
        rows.parts.resize(parts);
        install(list, std::move(rows));
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SCALARS]

TEST_CASE("A postfix program takes its operands in the order they were pushed", "[rhino][evaluation]") {
    const auto [operations, expected] = GENERATE(table<std::vector<rhino_operation>, double>(
        {{{literal(11.0), literal(5.0), literal(3.0), opcode(rhino_operation_kind_subtract), opcode(rhino_operation_kind_multiply), literal(-4.0), opcode(rhino_operation_kind_divide)}, -5.5},
            {{literal(2.0), literal(10.0), opcode(rhino_operation_kind_power)}, 1024.0},
            {{literal(1000.0), literal(10.0), opcode(rhino_operation_kind_logarithm)}, 3.0},
            {{literal(2.0), literal(std::numbers::pi / 3.0), opcode(rhino_operation_kind_cosine)}, 1.0},
            {{literal(1.0), literal(0.0), opcode(rhino_operation_kind_arctangent)}, std::numbers::pi / 2.0},
            {{literal(2.0), literal(3.0), opcode(rhino_operation_kind_less)}, 1.0},
            {{opcode(rhino_operation_kind_modifier, 0b0011U)}, 1.0},
            {{opcode(rhino_operation_kind_modifier, 0b0110U)}, 0.0},
            {{opcode(rhino_operation_kind_modifier, 0U)}, 0.0}}));
    CAPTURE(operations.back().kind, operations.back().component);
    auto [list, program] = Expression{operations};
    list.interaction.modifiers = 0b1011U;
    CHECK_THAT(evaluate(Reader{list, viewless(list, since), 0U}, program), Catch::Matchers::WithinAbs(expected, 1e-12));
}

TEST_CASE("Parts sharing one program each read it through their own frame", "[rhino][evaluation]") {
    const auto kind = GENERATE(rhino_operation_kind_placed, rhino_operation_kind_screen);
    CAPTURE(kind);
    constexpr double source = 12.0;
    constexpr std::array offsets{2.0, 7.0};
    const auto position = kind == rhino_operation_kind_placed ? opcode(kind, 2U) : opcode(kind, 0U, 0U, source);
    auto [list, program] = Expression{{position, literal(3.0), opcode(rhino_operation_kind_multiply)}, {}, offsets.size() + 1U};
    Evaluation& evaluation = evaluation_for(list, 0U);
    evaluation.screen = evaluation.unproject = ON_Xform::IdentityTransformation;
    evaluation.placements.back().frame.origin = ON_3dPoint{source, 0.0, 0.0};
    std::ranges::for_each(indices_of(offsets), [&](std::uint32_t part) {
        CAPTURE(part);
        evaluation.placements[part].frame.inverse = ON_Xform::TranslationTransformation(-offsets[part], 0.0, 0.0);
        CHECK_THAT(evaluate(Reader{list, evaluation, part}, program), Catch::Matchers::WithinAbs(3.0 * (source - offsets[part]), 0.0));
    });
}

TEST_CASE("A ghost reads the values before an edit, and a drag the rows and values of its press", "[rhino][evaluation]") {
    auto [list, program] = Expression{{opcode(rhino_operation_kind_component), literal(2.0), opcode(rhino_operation_kind_multiply)}, {4.0}};
    track(list, 0U, 5.0, 9.0);
    auto& shown = viewless(list, since);
    const auto read = [&program](const Reader& reader, Source source) { return evaluate(reader.at(source), program); };
    const Reader edited{list, shown, 0U};
    CHECK(std::array{read(edited, Source::current), read(edited, Source::initial), read(edited, Source::current)} == std::array{10.0, 8.0, 10.0});

    auto base = base_of(list, shown);
    const Reader press{base.snapshot, base.evaluation, 0U};
    Rows replacement = *list.rows;
    replacement.operations[1] = literal(3.0);
    replacement.values = {7.0};
    define(list, std::move(replacement), since);
    CHECK_THAT(read(Reader{list, viewless(list, since), 0U}, Source::current), Catch::Matchers::WithinAbs(21.0, 0.0));
    CHECK(std::array{read(press, Source::current), read(press, Source::initial)} == std::array{10.0, 10.0});
}

TEST_CASE("Taken remembers the last fitting anchor for each ordered pair", "[rhino][evaluation]") {
    List list{values::Registration{test::display_callbacks}, {}, {}, std::make_shared<const Rows>()};
    constexpr auto anchors = 3U;
    constexpr std::array pairs{std::pair{0U, 1U}, std::pair{0U, 2U}, std::pair{1U, 0U}};
    Rows rows{};
    rows.operations = pairs | std::views::transform([](const auto& ordered) static { return opcode(rhino_operation_kind_taken, ordered.first, ordered.second); }) | std::ranges::to<std::vector>();
    rows.parts.resize(anchors + pairs.size());
    std::ranges::for_each(indices_of(pairs), [&](std::uint32_t index) { rows.parts[anchors + index].shown.program = {.first = index, .count = 1U}; });
    install(list, std::move(rows));
    Evaluation& evaluation = evaluation_for(list, 0U);
    View view{};
    view.device = ON_Xform::IdentityTransformation;
    view.port = ON_4iRect{0, 0, 100, 100};
    constexpr std::array readings{
        std::pair{std::array{80.0, 20.0, 0.0}, std::array{false, false, false}},
        std::pair{std::array{130.0, -40.0, 120.0}, std::array{false, false, false}},
        std::pair{std::array{130.0, 20.0, 120.0}, std::array{true, false, false}},
        std::pair{std::array{130.0, -40.0, 120.0}, std::array{true, false, false}},
        std::pair{std::array{130.0, 20.0, 100.0}, std::array{true, true, false}},
        std::pair{std::array{80.0, -40.0, 100.0}, std::array{false, true, true}},
        std::pair{std::array{130.0, -40.0, 20.0}, std::array{false, true, true}},
        std::pair{std::array{80.0, 20.0, 100.0}, std::array{false, true, true}}
    };
    std::ranges::for_each(readings, [&](const auto& reading) {
        const auto& [positions, expected] = reading;
        CAPTURE(positions);
        std::ranges::for_each(indices_of(positions), [&](std::uint32_t part) {
            auto& frame = evaluation.placements[part].frame;
            frame.ahead = true;
            frame.origin = ON_3dPoint{positions[part], 50.0, 0.0};
        });
        take(list, evaluation, view);
        std::array<bool, pairs.size()> taken{};
        std::ranges::transform(indices_of(pairs), taken.begin(), [&](std::uint32_t index) {
            const auto part = anchors + index;
            return evaluate(Reader{list, evaluation, part}, list.rows->parts[part].shown) > 0.5;
        });
        CHECK(taken == expected);
    });
}

// --- [TRANSITIONS]

TEST_CASE("Cubic easing follows the time coordinate of the curve and allows overshoot", "[rhino][evaluation]") {
    const int step = GENERATE(range(1, 10));
    const double height = GENERATE(1.0, 2.0);
    CAPTURE(step, height);
    const double t = step / 10.0;
    const double share = t * t * t + 3.0 * height * t * (1.0 - t);
    auto [list, _] = Expression{{}, {10.0}};
    REQUIRE(ease(list, 0U, std::array{30.0}, {.seconds = 1.0, .y1 = height, .y2 = height, .easing = rhino_easing_bezier}, since).has_value());
    const auto elapsed = std::chrono::milliseconds{step * step * step};
    CHECK_THAT(Reader(list, viewless(list, since + elapsed), 0U).value(0U), Catch::Matchers::WithinAbs(std::lerp(10.0, 30.0, share), 1e-10));
}

TEST_CASE("A transition longer than the clock can count settles at the end of time", "[rhino][evaluation]") {
    const auto seconds = GENERATE(1.0e12, std::numeric_limits<double>::max());
    CAPTURE(seconds);
    auto [list, _] = Expression{{}, {10.0}};
    REQUIRE(ease(list, 0U, std::array{30.0}, {.seconds = seconds, .easing = rhino_easing_linear}, since).has_value());
    CHECK(list.settled == Clock::time_point::max());
}

// --- [STATES]

TEST_CASE("A part shows the strongest state of its own group, chosen only while its value is", "[rhino][evaluation]") {
    const auto [marked, press, hovered, value, expected] = GENERATE(table<Mark_state, std::optional<Press>, std::optional<std::uint32_t>, double, rhino_style_state>(
        {{{.selected = true, .locked = true}, Press{0U, true}, 0U, 2.0, rhino_style_state_disabled},
            {{.selected = true}, Press{0U, true}, 0U, 2.0, rhino_style_state_faulted},
            {{.selected = true}, Press{0U, false}, 0U, 2.0, rhino_style_state_pressed},
            {{.selected = true}, std::nullopt, 0U, 3.0, rhino_style_state_selected},
            {{}, std::nullopt, 0U, 2.0, rhino_style_state_selected},
            {{}, std::nullopt, 0U, 3.0, rhino_style_state_hover},
            {{}, Press{2U, true}, 2U, 3.0, rhino_style_state_idle}}));
    CAPTURE(marked.selected, marked.locked, press.has_value(), hovered.has_value(), value);
    Rows rows{};
    rows.parts.resize(3U);
    rows.parts.front().input = test::Placed_primitive::command(rhino_input_kind_choose, 2.0);
    rows.parts.back().group = 2U;
    rows.facts.resize(rows.parts.size());
    List_snapshot list{.rows = std::make_shared<const Rows>(std::move(rows))};
    list.values = {{.current = value}};
    list.marked = {marked, {}, {}};
    CHECK(state_of(list, 1U, Interaction{.hovered = hovered, .pressed = press}) == expected);
}

// --- [LOOKS]

TEST_CASE("A gradient holds its end colors beyond its stops and steps where both stand in one place", "[rhino][evaluation]") {
    const auto [span, offset, mix] = GENERATE(table<double, double, double>({{4.0, -1.0, 0.0}, {4.0, 1.5, 0.375}, {4.0, 5.0, 1.0}, {0.0, 0.0, 0.0}, {0.0, 0.5, 1.0}}));
    CAPTURE(span, offset);
    constexpr double start = -3.0;
    Rows rows{};
    rows.stops = {{.position = {.constant = start}, .color = {.argb = 0xFFFF0000U}}, {.position = {.constant = start + span}, .color = {.argb = 0xFF0000FFU}}};
    auto& paint = std::span{rows.styles.emplace_back().states}[rhino_style_state_idle].fill;
    paint.at.constant = start + offset;
    paint.stops.count = 2U;
    paint.color.argb = 0xFF00FF00U;
    CHECK_THAT(channels(fill_of(std::move(rows))), Catch::Matchers::RangeEquals(std::array{255.0 * (1.0 - mix), 0.0, 255.0 * mix, 0.0}, test::Tolerance{1.0}));
}

TEST_CASE("An HSVA paint replaces its fallback color and turns opacity into the transparency Rhino stores", "[rhino][evaluation]") {
    const auto [alpha, transparency, halved] = GENERATE(table<double, double, double>({{-0.5, 255.0, 255.0}, {0.25, 191.25, 223.125}, {1.0, 0.0, 127.5}, {1.5, 0.0, 127.5}}));
    CAPTURE(alpha);
    Rows rows{};
    rows.scalars = {{.constant = 2.0 * std::numbers::pi / 3.0}, {.constant = 1.0}, {.constant = 0.5}, {.constant = alpha}};
    auto& paint = std::span{rows.styles.emplace_back().states}[rhino_style_state_idle].fill;
    paint.color_components.count = 4U;
    paint.color.argb = 0xFFFF0000U;
    const auto fill = fill_of(std::move(rows));
    CHECK_THAT(channels(fill), Catch::Matchers::RangeEquals(std::array{0.0, 127.5, 0.0, transparency}, test::Tolerance{1.0}));
    CHECK_THAT(channels(with_opacity(fill, 0.5)), Catch::Matchers::RangeEquals(std::array{0.0, 127.5, 0.0, halved}, test::Tolerance{1.0}));
}

TEST_CASE("A viewport counts as dark where white contrasts more than black by the sRGB luminance of WCAG", "[rhino][evaluation]") {
    const auto [red, green, blue, expected] = GENERATE(table<int, int, int, bool>({{117, 117, 117, true}, {118, 118, 118, false}, {255, 0, 0, false}, {0, 0, 255, true}}));
    CAPTURE(red, green, blue);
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
    const auto view = view_of(pipeline);
    REQUIRE(view.has_value());
    CHECK(view->dark == expected);
}

TEST_CASE("A list draws its alternate palette where the viewport is not as dark as the list was written for", "[rhino][evaluation]") {
    const auto [dark, presence, expected] = GENERATE(table<bool, rhino_presence_flags, ON_Color>(
        {{false, rhino_presence_flags_none, ON_Color{17, 35, 55, 127}},
            {true, rhino_presence_flags_dark, ON_Color{17, 35, 55, 127}},
            {true, rhino_presence_flags_none, ON_Color{211, 143, 81, 191}},
            {false, rhino_presence_flags_dark, ON_Color{211, 143, 81, 191}}}));
    CAPTURE(magic_enum::enum_flags_name(presence), dark);
    Rows rows{};
    rows.presence = presence;
    rows.alternate = 2U;
    rows.styles.resize(4U);
    std::span{rows.styles[1U].states}[rhino_style_state_hover].fill.color.argb = 0x80112337U;
    std::span{rows.styles[3U].states}[rhino_style_state_hover].fill.color.argb = 0x40D38F51U;
    CHECK(fill_of(std::move(rows), 1U, rhino_style_state_hover, dark) == expected);
}

// --- [SCALES]

TEST_CASE("Scale curves place known values at known fractions and read them back", "[rhino][evaluation]") {
    const auto [start, end, kind, parameter, fraction, expected] = GENERATE(table<double, double, rhino_scale_curve_kind, double, double, double>(
        {{-6.0, 14.0, rhino_scale_curve_kind_linear, 0.0, 1.5, 24.0},
            {14.0, -6.0, rhino_scale_curve_kind_linear, 0.0, 0.25, 9.0},
            {1.0, 1000.0, rhino_scale_curve_kind_logarithmic, 10.0, 1.0 / 3.0, 10.0},
            {64.0, 4.0, rhino_scale_curve_kind_logarithmic, 10.0, 0.25, 32.0},
            {-10.0, 10.0, rhino_scale_curve_kind_symmetric_logarithmic, 1.0, 0.75, std::sqrt(11.0) - 1.0},
            {0.0, 4.0, rhino_scale_curve_kind_power, 2.0, 0.25, 2.0},
            {0.0, 360.0, rhino_scale_curve_kind_periodic, 360.0, 0.5, 180.0}}));
    CAPTURE(start, end, kind, parameter, fraction);
    const Scale scale{.range = {start, end}, .curve = {.parameter = parameter, .kind = kind}};
    CHECK_THAT(scale.fraction_of(expected), Catch::Matchers::WithinAbs(fraction, 1e-12));
    CHECK_THAT(scale.value_at(fraction).value_or(std::numeric_limits<double>::quiet_NaN()), Catch::Matchers::WithinRel(expected, 1e-12));
}

TEST_CASE("A collapsed range or the logarithm of zero cannot place a value", "[rhino][evaluation]") {
    const auto [start, end, kind] = GENERATE(table<double, double, rhino_scale_curve_kind>({{3.0, 3.0, rhino_scale_curve_kind_linear}, {0.0, 10.0, rhino_scale_curve_kind_logarithmic}}));
    CAPTURE(start, end, kind);
    CHECK_FALSE(Scale{.range = {start, end}, .curve = {.parameter = 10.0, .kind = kind}}.value_at(0.25).has_value());
}

}
