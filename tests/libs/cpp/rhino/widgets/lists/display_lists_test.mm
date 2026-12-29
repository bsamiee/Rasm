#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "display_lists_fuzzer.hxx"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/session.h"
#include "rhino/viewport/displays.hxx"
#include "rhino/viewport/drawings.h"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino_host/evaluated_list.hxx"
#include "rhino_host/library_session.hxx"
#include "testing/corpus.hxx"
#include "testing/string_makers.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto max_index = std::numeric_limits<std::uint32_t>::max();
constexpr auto infinity = std::numeric_limits<double>::infinity();
constexpr auto subnormal = std::numeric_limits<double>::denorm_min();
constexpr auto nonfinite = std::numeric_limits<double>::quiet_NaN();
constexpr auto point = test::Placed_primitive::point_at({});

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto component(std::uint32_t index) -> rhino_operation { return {.component = index, .kind = rhino_operation_kind_component}; }

constexpr auto placed(std::uint32_t part, std::uint32_t axis = 0U) -> rhino_operation { return {.component = part, .axis = axis, .kind = rhino_operation_kind_placed}; }

constexpr auto program(std::uint32_t first, std::uint32_t count = 1U) -> rhino_scalar { return {.program = {.first = first, .count = count}}; }

constexpr rhino_part shown_part{.xaxis = {.x = 1.0}, .yaxis = {.y = 1.0}, .shown = {.constant = 1.0}, .repeat = {.constant = 1.0}};

struct Statement {
    std::vector<rhino_component> components = std::vector<rhino_component>(3U);
    std::vector<double> values{3.25, -7.5, 14.0};
    std::vector<rhino_operation> operations{};
    std::vector<rhino_scalar> scalars = std::vector<rhino_scalar>(12U);
    std::vector<rhino_piece> pieces{{.radix = 12.0}};
    std::vector<rhino_format> formats{{.factor = -2.5, .dimension = 3, .kind = rhino_format_kind_number}};
    std::vector<rhino_graduation> graduations{{.marks = {.count = 3U}}};
    std::vector<rhino_stop> stops{{.color_components = {.count = 4U}}};
    std::vector<rhino_style> styles = std::vector<rhino_style>(1U);
    std::vector<rhino_font> fonts{
        {.weight = std::to_underlying(ON_Font::Default.FontWeight()), .style = std::to_underlying(ON_Font::Default.FontStyle()), .stretch = std::to_underlying(ON_Font::Default.FontStretch())}
    };
    std::vector<rhino_readout_run> runs{{.format = max_index, .kind = rhino_readout_kind_text}};
    std::vector<rhino_track> tracks{{.path = {.places = {.count = 6U}, .degree = 1}}};
    std::vector<rhino_motion> motions{
        {.plane = rhino::values::plane_record(ON_xy_plane), .spans = {.count = 6U}, .components = {.count = 3U}, .axes = 7U, .kind = rhino_motion_kind_translate},
        {.plane = rhino::values::plane_record(ON_xy_plane), .components = {.count = 1U}, .axes = 7U, .kind = rhino_motion_kind_scale}
    };
    std::vector<rhino_join> joins{{.component = 2U}};
    std::vector<rhino_drag> drags = std::vector<rhino_drag>(1U);
    std::vector<const void*> geometries{};
    std::vector<rhino_primitive> primitives{
        {.data = {.path = {.curve = {.places = {.count = 6U}, .degree = 1}}}, .kind = rhino_primitive_kind_path},
        {.data = {.ruler = {.spacing = 5.0, .tick_spacing = 3.5, .flags = rhino_ruler_flags_faces_normal}}, .kind = rhino_primitive_kind_ruler}
    };
    std::vector<rhino_part> parts = drawing(2U);
    std::uint32_t alternate{};

    static auto drawing(std::uint32_t primitives, rhino_place origin = {}) -> std::vector<rhino_part> {
        auto part = shown_part;
        part.origin = origin;
        part.primitives.count = primitives;
        return {part};
    }

    auto list() const [[clang::lifetimebound]] -> rhino_display_list {
        rhino_display_list spec{};
        spec.scale = 1.0;
        spec.alternate = alternate;
        test::set_pool(spec, rhino_display_pool_components, components);
        test::set_pool(spec, rhino_display_pool_values, values);
        test::set_pool(spec, rhino_display_pool_operations, operations);
        test::set_pool(spec, rhino_display_pool_scalars, scalars);
        test::set_pool(spec, rhino_display_pool_pieces, pieces);
        test::set_pool(spec, rhino_display_pool_formats, formats);
        test::set_pool(spec, rhino_display_pool_graduations, graduations);
        test::set_pool(spec, rhino_display_pool_stops, stops);
        test::set_pool(spec, rhino_display_pool_styles, styles);
        test::set_pool(spec, rhino_display_pool_fonts, fonts);
        test::set_pool(spec, rhino_display_pool_readout_runs, runs);
        test::set_pool(spec, rhino_display_pool_tracks, tracks);
        test::set_pool(spec, rhino_display_pool_motions, motions);
        test::set_pool(spec, rhino_display_pool_joins, joins);
        test::set_pool(spec, rhino_display_pool_drags, drags);
        test::set_pool(spec, rhino_display_pool_geometries, geometries);
        test::set_pool(spec, rhino_display_pool_primitives, primitives);
        test::set_pool(spec, rhino_display_pool_parts, parts);
        return spec;
    }
};

struct Display : test::Library_session {
    Statement stated{};
    rhino_handle handle{};

    Display() {
        ON::Begin();
        REQUIRE(opened == rhino_status_done);
    }

    auto add(const rhino_display_list& list) -> rhino_refused_row {
        rhino_refused_row refused{};
        const auto status = rhino_display_list_add(ownership.get(), &list, test::display_callbacks, &handle, &refused);
        REQUIRE(refused.status == status);
        return refused;
    }

    auto expect(rhino_status want) -> void {
        const auto refused = add(stated.list());
        CAPTURE(refused.pool, refused.row);
        CHECK(refused.status == want);
    }

    auto define(const rhino_display_list& list) const -> rhino_status { return rhino_display_list_define(ownership.get(), handle, &list, nullptr); }

    auto set(std::uint32_t first, std::span<const double> values) const -> rhino_status { return rhino_display_list_values_set(ownership.get(), handle, first, values.data(), values.size(), {}); }

    auto bounds() const -> ON_BoundingBox {
        rhino_bounding_box box{};
        REQUIRE(rhino_display_list_bounds_read(ownership.get(), handle, 0U, {}, &box) == rhino_status_done);
        return ON_BoundingBox{std::bit_cast<ON_3dPoint>(box.min), std::bit_cast<ON_3dPoint>(box.max)};
    }

    auto check_drawn_at(const ON_3dPoint& place) const -> void {
        const auto drawn = bounds();
        CHECK(drawn.m_min == place);
        CHECK(drawn.m_max == place);
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PARAMETERS]

TEST_CASE_METHOD(Display, "Scalar program operands name an existing component, part and placed axis", "[rhino][lists]") {
    const auto [operation, want] = GENERATE(table<rhino_operation, rhino_status>(
        {{placed(0U, 2U), rhino_status_done},
            {placed(0U, 3U), rhino_status_invalid},
            {component(3U), rhino_status_out_of_range},
            {rhino_operation{.component = 1U, .kind = rhino_operation_kind_state, .second = 1U + std::to_underlying(rhino_style_state_hover)}, rhino_status_out_of_range}}));
    CAPTURE(operation.kind, operation.component, operation.axis, operation.second);
    stated.operations = {operation};
    stated.scalars.back() = program(0U);
    expect(want);
}

TEST_CASE_METHOD(Display, "A component batch must supply exactly one finite value per component", "[rhino][lists]") {
    const auto check_refused = [this](const std::vector<double>& values, std::optional<std::uint32_t> row = std::nullopt) {
        CAPTURE(values);
        stated.values = values;
        const auto refused = add(stated.list());
        CHECK(refused.status == rhino_status_invalid);
        CHECK(refused.pool == rhino_display_pool_values);
        CHECK(refused.row == row.value_or(refused.row));
    };
    SECTION("A batch one value short or one value long") { check_refused(GENERATE(std::vector{3.25, -7.5}, std::vector{3.25, -7.5, 14.0, 0.0})); }
    SECTION("A nonfinite value names its own row") {
        const auto [values, row] = GENERATE(table<std::vector<double>, std::uint32_t>({{{nonfinite, -7.5, 14.0}, 0U}, {{3.25, infinity, 14.0}, 1U}, {{3.25, -7.5, -infinity}, 2U}}));
        check_refused(values, row);
    }
}

// --- [FORMATS]

TEST_CASE_METHOD(Display, "Mixed-radix pieces require positive radix and nonnegative padding", "[rhino][lists]") {
    const auto [radix, padding, want] = GENERATE(table<double, std::int32_t, rhino_status>({{12.0, 0, rhino_status_done}, {0.0, 2, rhino_status_out_of_range}, {60.0, -1, rhino_status_invalid}}));
    CAPTURE(radix, padding);
    stated.pieces = {{.radix = radix, .padding = padding}};
    expect(want);
}

TEST_CASE_METHOD(Display, "A unit conversion needs a normal factor and a dimension from zero through three", "[rhino][lists]") {
    const auto [factor, dimension, want] = GENERATE(table<double, std::int32_t, rhino_status>(
        {{2.5, 0, rhino_status_done},
            {-2.5, 3, rhino_status_done},
            {0.0, 1, rhino_status_invalid},
            {subnormal, 1, rhino_status_invalid},
            {infinity, 1, rhino_status_invalid},
            {1.0, -1, rhino_status_invalid},
            {1.0, 4, rhino_status_invalid}}));
    CAPTURE(factor, dimension);
    stated.formats.front().factor = factor;
    stated.formats.front().dimension = dimension;
    expect(want);
}

// --- [MOTIONS]

TEST_CASE_METHOD(Display, "A track with explicit places requires at least two complete points and a positive degree", "[rhino][lists]") {
    const auto [count, degree, want] =
        GENERATE(table<std::uint32_t, std::int32_t, rhino_status>({{6U, 1, rhino_status_done}, {3U, 1, rhino_status_invalid}, {6U, 0, rhino_status_invalid}, {0U, 1, rhino_status_out_of_range}}));
    CAPTURE(count, degree);
    stated.tracks.front().path = {.places = {.count = count}, .degree = degree};
    expect(want);
}

TEST_CASE_METHOD(Display, "A motion names at least one component and its axes and spans match them except for uniform scale", "[rhino][lists]") {
    const auto [kind, axes, components, spans, want] = GENERATE(table<rhino_motion_kind, std::uint32_t, std::uint32_t, std::uint32_t, rhino_status>(
        {{rhino_motion_kind_translate, 7U, 3U, 6U, rhino_status_done},
            {rhino_motion_kind_scale, 7U, 1U, 2U, rhino_status_done},
            {rhino_motion_kind_along, 7U, 1U, 0U, rhino_status_done},
            {rhino_motion_kind_translate, 8U, 3U, 0U, rhino_status_invalid},
            {rhino_motion_kind_translate, 3U, 1U, 0U, rhino_status_invalid},
            {rhino_motion_kind_scale, 7U, 2U, 0U, rhino_status_invalid},
            {rhino_motion_kind_translate, 1U, 1U, 4U, rhino_status_invalid},
            {rhino_motion_kind_along, 1U, 0U, 0U, rhino_status_invalid},
            {rhino_motion_kind_translate, 0U, 0U, 0U, rhino_status_invalid},
            {rhino_motion_kind_rotate, 0U, 0U, 0U, rhino_status_invalid}}));
    CAPTURE(kind, axes, components, spans);
    stated.motions = {{.plane = rhino::values::plane_record(ON_xy_plane), .spans = {.count = spans}, .components = {.count = components}, .axes = axes, .kind = kind}};
    expect(want);
}

TEST_CASE_METHOD(Display, "A drag distance may end at the last scalar but cannot wrap into the pool", "[rhino][lists]") {
    const auto size = static_cast<std::uint32_t>(stated.scalars.size());
    const auto [distance, want] = GENERATE_COPY(table<rhino_range, rhino_status>(
        {{{0U, 0U}, rhino_status_done},
            {{0U, 1U}, rhino_status_done},
            {{0U, 2U}, rhino_status_invalid},
            {{size - 1U, 1U}, rhino_status_done},
            {{size - 1U, 2U}, rhino_status_out_of_range},
            {{size, 0U}, rhino_status_done},
            {{size, 1U}, rhino_status_out_of_range},
            {{size + 1U, 0U}, rhino_status_out_of_range},
            {{size - 1U, max_index}, rhino_status_out_of_range},
            {{max_index, 2U}, rhino_status_out_of_range}}));
    CAPTURE(distance.first, distance.count);
    stated.drags.front().distance = distance;
    expect(want);
}

TEST_CASE_METHOD(Display, "Input kinds validate only the operands used by that gesture", "[rhino][lists]") {
    const auto [input, want] = GENERATE(table<rhino_input, rhino_status>(
        {{{.drag = max_index, .component = max_index, .candidate_style = max_index, .kind = rhino_input_kind_press}, rhino_status_done},
            {{.component = 3U, .kind = rhino_input_kind_choose}, rhino_status_out_of_range},
            {{.drag = 1U, .kind = rhino_input_kind_hold}, rhino_status_out_of_range},
            {{.joins = {.count = 1U}, .places = {.count = 3U}, .kind = rhino_input_kind_enclose}, rhino_status_done},
            {{.joins = {.count = 1U}, .places = {.count = 6U}, .kind = rhino_input_kind_enclose}, rhino_status_invalid},
            {{.candidate_style = 1U, .kind = rhino_input_kind_carry}, rhino_status_out_of_range}}));
    CAPTURE(input.kind, input.drag, input.component, input.candidate_style, input.joins.count, input.places.count);
    stated.parts.front().input = input;
    expect(want);
}

// --- [STYLES]

TEST_CASE_METHOD(Display, "Color component overrides are absent or exactly four HSVA scalars", "[rhino][lists]") {
    const auto [count, want] = GENERATE(table<std::uint32_t, rhino_status>({{0U, rhino_status_done}, {4U, rhino_status_done}, {3U, rhino_status_invalid}, {5U, rhino_status_invalid}}));
    CAPTURE(count);
    stated.stops = {{.color_components = {.count = count}}};
    expect(want);
}

TEST_CASE_METHOD(Display, "Only a live bitmap can supply a shadow after a drawing slot is reused", "[rhino][lists]") {
    const auto [kind, replacement, reason] = GENERATE(table<rhino_drawing_kind, std::optional<rhino_drawing_kind>, rhino_status>(
        {{rhino_drawing_kind_bitmap, std::nullopt, rhino_status_done},
            {rhino_drawing_kind_path, std::nullopt, rhino_status_mismatched},
            {rhino_drawing_kind_bitmap, rhino_drawing_kind_bitmap, rhino_status_missing}}));
    CAPTURE(kind, replacement.has_value());
    std::uint32_t pixel = 0xFF8000FFU;
    const rhino_drawing bitmap{
        .kind = rhino_drawing_kind_bitmap,
        .data = {.bitmap = {.data = &pixel, .length = sizeof(pixel), .stride = sizeof(pixel), .region = {.width = 1, .height = 1}, .format = rhino_pixel_format_bgra8, .pixel_size = sizeof(pixel)}}
    };
    constexpr std::array<rhino_path_segment, 3> segments{
        {{.point_count = 1U, .starts = true}, {.points = {{.x = 1.0}}, .point_count = 1U}, {.points = {{.y = 1.0}}, .point_count = 1U, .closes = true}}
    };
    const rhino_drawing path{
        .kind = rhino_drawing_kind_path, .data = {.path = {.segments = segments.data(), .count = segments.size(), .fill = {.kind = rhino_path_fill_kind_color, .data = {.color = {.argb = pixel}}}}}
    };
    const auto draw = [&](rhino_drawing_kind source) {
        rhino_handle drawing{};
        REQUIRE(rhino_drawing_add(ownership.get(), source == rhino_drawing_kind_path ? &path : &bitmap, &drawing) == rhino_status_done);
        return drawing;
    };
    const auto drawing = draw(kind);
    stated.styles.front().shadow.image = drawing;
    std::ranges::for_each(replacement, [&](rhino_drawing_kind next) {
        REQUIRE(rhino_session_release(ownership.get(), drawing) == rhino_status_done);
        REQUIRE(draw(next).index == drawing.index);
    });
    expect(reason);
}

TEST_CASE_METHOD(Display, "A corrupt style reports the first offending row even after a valid prefix", "[rhino][lists]") {
    const auto first = GENERATE(range(0U, 8U));
    CAPTURE(first);
    stated.styles.resize(first + 2U);
    stated.styles[first].font = 1U;
    stated.styles.back().approach.t1 = nonfinite;
    const auto refused = add(stated.list());
    CHECK(refused.status == rhino_status_out_of_range);
    CHECK(refused.pool == rhino_display_pool_styles);
    CHECK(refused.row == first);
}

TEST_CASE_METHOD(Display, "Alternate palettes require exactly two equal style banks", "[rhino][lists]") {
    const auto [styles, alternate, want] = GENERATE(
        table<std::size_t, std::uint32_t, rhino_status>({{1U, 0U, rhino_status_done}, {4U, 2U, rhino_status_done}, {3U, 2U, rhino_status_invalid}, {2U, (max_index / 2U) + 2U, rhino_status_invalid}}));
    CAPTURE(styles, alternate);
    stated.styles.resize(styles);
    stated.alternate = alternate;
    expect(want);
}

TEST_CASE_METHOD(Display, "Alternate styles can reference the primary bank only", "[rhino][lists]") {
    const auto [style, want] = GENERATE(table<std::uint32_t, rhino_status>({{0U, rhino_status_done}, {1U, rhino_status_out_of_range}}));
    CAPTURE(style);
    stated.styles.resize(2U);
    stated.alternate = 1U;
    stated.parts.front().style = style;
    expect(want);
}

// --- [PRIMITIVES]

TEST_CASE_METHOD(Display, "Graduation uses a positive step unless explicit marks are provided", "[rhino][lists]") {
    const auto [step, count, want] = GENERATE(
        table<double, std::uint32_t, rhino_status>({{0.25, 0U, rhino_status_done}, {0.0, 3U, rhino_status_done}, {0.0, 0U, rhino_status_out_of_range}, {1.0, 13U, rhino_status_out_of_range}}));
    CAPTURE(step, count);
    stated.graduations = {{.step = step, .marks = {.count = count}}};
    expect(want);
}

TEST_CASE_METHOD(Display, "Only a plane-facing ruler needs a valid plane", "[rhino][lists]") {
    const auto [flags, plane, want] = GENERATE(table<rhino_ruler_flags, rhino_plane, rhino_status>(
        {{rhino_ruler_flags_faces_normal, {}, rhino_status_done},
            {rhino_ruler_flags_faces_plane, rhino::values::plane_record(ON_xy_plane), rhino_status_done},
            {rhino_ruler_flags_faces_plane, {}, rhino_status_invalid}}));
    CAPTURE(magic_enum::enum_flags_name(flags), plane.xaxis.x);
    auto& ruler = stated.primitives.back().data.ruler;
    ruler.plane = plane;
    ruler.flags = flags;
    expect(want);
}

TEST_CASE_METHOD(Display, "Only numeric readouts require a format index", "[rhino][lists]") {
    const auto [kind, format, want] = GENERATE(table<rhino_readout_kind, std::uint32_t, rhino_status>(
        {{rhino_readout_kind_text, max_index, rhino_status_done},
            {rhino_readout_kind_value, 1U, rhino_status_out_of_range},
            {std::bit_cast<rhino_readout_kind>(std::uint16_t{99}), 0U, rhino_status_invalid}}));
    CAPTURE(+std::to_underlying(kind), format);
    stated.runs = {{.format = format, .kind = kind}};
    expect(want);
}

TEST_CASE_METHOD(Display, "A path has either control places or samples with four span scalars", "[rhino][lists]") {
    const auto [places, samples, spans, degree, want] = GENERATE(table<std::uint32_t, std::uint32_t, std::uint32_t, std::int32_t, rhino_status>(
        {{6U, 0U, 0U, 1, rhino_status_done},
            {0U, 2U, 4U, 1, rhino_status_done},
            {6U, 2U, 4U, 1, rhino_status_invalid},
            {0U, 1U, 4U, 1, rhino_status_invalid},
            {0U, 2U, 0U, 1, rhino_status_invalid},
            {3U, 0U, 0U, 1, rhino_status_invalid},
            {6U, 0U, 0U, 0, rhino_status_invalid}}));
    CAPTURE(places, samples, spans, degree);
    stated.primitives.front().data.path = {.curve = {.places = {.count = places}, .degree = degree}, .samples = {.count = samples}, .spans = {.count = spans}};
    expect(want);
}

TEST_CASE_METHOD(Display, "A list keeps a curve its caller changes or no longer names", "[rhino][lists]") {
    const bool edged = GENERATE(false, true);
    CAPTURE(edged);
    const ON_3dPoint end{5.0, 6.0, 7.0};
    ON_LineCurve line{ON_3dPoint::Origin, end};
    std::array<ON_3dPoint, 8> corners{};
    REQUIRE(ON_BoundingBox{ON_3dPoint::Origin, end}.GetCorners(corners.data()));
    const std::unique_ptr<ON_Brep> brep{ON_BrepBox(corners.data())};
    REQUIRE(brep);
    const ON_Curve& source = edged ? static_cast<const ON_Curve&>(brep->m_E[0]) : line;
    const ON_BoundingBox held = source.BoundingBox();
    stated.primitives = {{.kind = rhino_primitive_kind_geometry}};
    stated.parts.front().primitives.count = 1U;
    stated.geometries = {static_cast<const ON_Geometry*>(&source)};
    REQUIRE(add(stated.list()).status == rhino_status_done);
    REQUIRE((edged ? brep->Transform(ON_Xform::TranslationTransformation(17.0, 19.0, 23.0)) : line.SetEndPoint(ON_3dPoint{17.0, 19.0, 23.0})));
    stated.geometries = {nullptr};
    REQUIRE(define(stated.list()) == rhino_status_done);
    stated.geometries = {nullptr, nullptr};
    CHECK(define(stated.list()) == rhino_status_out_of_range);
    const auto shown = bounds();
    CHECK(shown.m_min == held.m_min);
    CHECK(shown.m_max == held.m_max);
}

// --- [PROGRAMS]

TEST_CASE("Text and program rows are taken, measured and read as a model reads them", "[rhino][lists]") {
    const auto path = GENERATE(from_range(test::seeds_of("widgets/lists/display_lists_fuzzer_seed_corpus")));
    CAPTURE(path);
    const auto found = rhino::widgets::violation(test::bytes_of(path)).transform([](rhino::widgets::Mismatch mismatch) static { return magic_enum::enum_name(mismatch); });
    CHECK(found.value_or("") == "");
}

TEST_CASE_METHOD(Display, "A deep postfix sum needs its final addition", "[rhino][lists]") {
    const auto depth = GENERATE(33U, 65536U);
    CAPTURE(depth);
    constexpr rhino_operation one{.constant = 1.0, .kind = rhino_operation_kind_constant};
    constexpr rhino_operation addition{.kind = rhino_operation_kind_add};
    stated.operations = std::views::concat(std::views::repeat(one, depth), std::views::repeat(addition, depth - 1U)) | std::ranges::to<std::vector>();
    stated.primitives = {point};
    stated.parts = Statement::drawing(1U, {.x = program(0U, 2U * depth - 1U)});
    expect(rhino_status_done);
    check_drawn_at(ON_3dPoint{static_cast<double>(depth), 0.0, 0.0});
    stated.operations.back() = one;
    CHECK(define(stated.list()) == rhino_status_invalid);
}

// --- [LISTS]

TEST_CASE_METHOD(Display, "A placement chain follows its last source and rejects a cycle through the first part", "[rhino][lists]") {
    const auto count = GENERATE(1U, 2U, 7U, 65U);
    CAPTURE(count);
    stated.operations.resize(count);
    stated.primitives = {point};
    stated.parts = Statement::drawing(1U);
    stated.parts.resize(count, shown_part);
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t part) {
        stated.operations[part] = placed((part + 1U) % count);
        stated.parts[part].origin.x = program(part);
    });
    SECTION("Closing the chain cannot publish a handle") {
        handle.pool = max_index;
        expect(rhino_status_circular);
        CHECK(handle.pool == 0U);
    }
    SECTION("The first point follows the last part after an edit") {
        stated.operations.back() = component(0U);
        expect(rhino_status_done);
        check_drawn_at(ON_3dPoint{3.25, 0.0, 0.0});
        REQUIRE(set(0U, std::array{-3.25}) == rhino_status_done);
        check_drawn_at(ON_3dPoint{-3.25, 0.0, 0.0});
    }
}

TEST_CASE_METHOD(Display, "Authored part ranges must cover each primitive exactly once in any order", "[rhino][lists]") {
    const auto split = GENERATE(range(1U, 8U));
    const auto [gap, want] = GENERATE(table<int, rhino_status>({{-1, rhino_status_invalid}, {0, rhino_status_done}, {1, rhino_status_invalid}}));
    const auto reversed = GENERATE(false, true);
    CAPTURE(split, gap, reversed);
    stated.primitives.assign(8U, point);
    stated.parts.assign(2U, shown_part);
    stated.parts[reversed ? 1U : 0U].primitives.count = static_cast<std::uint32_t>(static_cast<int>(split) - gap);
    stated.parts[reversed ? 0U : 1U].primitives = {.first = split, .count = 8U - split};
    expect(want);
}

TEST_CASE_METHOD(Display, "A nonempty pool without storage reports its own identity", "[rhino][lists]") {
    const auto pool = GENERATE(from_range(magic_enum::enum_values<rhino_display_pool>()));
    CAPTURE(pool);
    rhino_display_list list{};
    list.scale = 1.0;
    std::span{list.pools}[std::to_underlying(pool)].count = 1U;
    const auto refused = add(list);
    CHECK(refused.status == rhino_status_invalid);
    CHECK(refused.pool == pool);
}

TEST_CASE_METHOD(Display, "A failed edit leaves the last complete coordinate change visible", "[rhino][lists]") {
    const auto axis = GENERATE(range(0U, 3U));
    const auto value = GENERATE(-11.0, 20.0);
    CAPTURE(axis, value);
    stated.operations = {component(0U), component(1U), component(2U)};
    stated.primitives = {test::Placed_primitive::point_at({.x = program(0U), .y = program(1U), .z = program(2U)})};
    stated.parts = Statement::drawing(1U);
    expect(rhino_status_done);
    REQUIRE(set(axis, std::array{value}) == rhino_status_done);
    SECTION("A range crosses the last component") { CHECK(set(2U, std::array{7.0, 8.0}) == rhino_status_out_of_range); }
    SECTION("The last coordinate is invalid") { CHECK(set(0U, std::array{6.0, nonfinite}) == rhino_status_invalid); }
    SECTION("A replacement has no scale") {
        auto unscaled = stated.list();
        unscaled.scale = 0.0;
        CHECK(define(unscaled) == rhino_status_out_of_range);
    }
    ON_3dPoint expected{3.25, -7.5, 14.0};
    expected[axis] = value;
    check_drawn_at(expected);
}

TEST_CASE("A bounds read resolves a list once after each value edit and reuses that resolve while nothing changes", "[rhino][lists]") {
    ON::Begin();
    Statement stated{};
    stated.operations = {component(0U)};
    stated.primitives = {point};
    stated.parts = Statement::drawing(1U, {.x = program(0U)});
    constexpr unsigned first_pool = 1U;
    constexpr auto list_pool = first_pool + rhino::viewport::Displays::pool_count;
    const auto scene = std::make_shared<rhino::widgets::Scene>(std::make_shared<rhino::viewport::Displays>(first_pool), list_pool, list_pool + 1U);
    constexpr rhino::widgets::Clock::time_point now{};
    const auto handle = rhino::widgets::add_list(*scene, stated.list(), test::display_callbacks, now, std::nullopt);
    REQUIRE(handle.has_value());
    const auto held = scene->lists.find(*handle);
    REQUIRE(held.has_value());
    const auto read = [&] {
        const auto bounds = rhino::widgets::read_bounds(*scene, *handle, 0U, {}, now);
        REQUIRE(bounds.has_value());
        return bounds->min.x;
    };
    const auto refreshes = [&list = *held->get()] {
        const auto evaluation = list.evaluation(0U);
        REQUIRE(evaluation.has_value());
        return evaluation->refreshes;
    };
    CHECK_THAT(read(), Catch::Matchers::WithinAbs(3.25, 0.0));
    const auto first = refreshes();
    CHECK_THAT(read(), Catch::Matchers::WithinAbs(3.25, 0.0));
    CHECK(refreshes() == first);
    REQUIRE(rhino::widgets::ease(*held->get(), 0U, std::array{-3.25}, {}, now).has_value());
    CHECK_THAT(read(), Catch::Matchers::WithinAbs(-3.25, 0.0));
    CHECK(refreshes() == first + 1U);
}
