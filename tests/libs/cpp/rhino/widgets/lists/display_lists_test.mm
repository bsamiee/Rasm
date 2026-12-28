#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "display_lists_fuzzer.hpp"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino_host/evaluated_list.hpp"
#include "rhino_host/library_session.hpp"
#include "testing/corpus.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unread = std::numeric_limits<std::uint32_t>::max();
constexpr auto nonfinite = std::numeric_limits<double>::quiet_NaN();
constexpr rhino_operation reads_component{.component = 0U, .kind = rhino_operation_kind_component};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto placed(std::uint32_t part, std::uint32_t axis = 0U) -> rhino_operation { return {.component = part, .axis = axis, .kind = rhino_operation_kind_placed}; }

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
    std::vector<rhino_readout_run> runs{{.format = unread, .kind = rhino_readout_kind_text}};
    std::vector<rhino_rail> rails{{.path = {.places = {.count = 6U}, .degree = 1}}};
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
    std::vector<rhino_part> parts{
        {.xaxis = {.x = 1.0},
            .yaxis = {.y = 1.0},
            .shown = {.constant = 1.0},
            .repeat = {.constant = 1.0},
            .input = {.drag = unread, .component = unread, .candidate_style = unread, .kind = rhino_input_kind_press},
            .primitives = {.count = 2U}}
    };
    std::uint32_t alternate{};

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
        test::set_pool(spec, rhino_display_pool_rails, rails);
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

    auto define() const -> rhino_status {
        const auto list = stated.list();
        return rhino_display_list_define(ownership.get(), handle, &list, nullptr);
    }

    auto bounds() const -> rhino_bounding_box {
        rhino_bounding_box box{};
        REQUIRE(rhino_display_list_bounds_read(ownership.get(), handle, 0U, {}, &box) == rhino_status_done);
        return box;
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Display, "A refused list names the pool and row of the first thing it misstates", "[rhino][lists]") {
    const auto [misstate, reason, pool, row] = GENERATE(table<void (*)(Statement&), rhino_status, rhino_display_pool, std::uint32_t>(
        {{[](Statement&) static {}, rhino_status_done, rhino_display_pool_components, 0U},
            {[](Statement& list) static { list.values.pop_back(); }, rhino_status_invalid, rhino_display_pool_values, 0U},
            {[](Statement& list) static { list.values.back() = nonfinite; }, rhino_status_invalid, rhino_display_pool_values, 2U},
            {[](Statement& list) static {
                 list.operations = {reads_component, placed(0U, 3U)};
                 list.scalars.back().program = {.first = 1U, .count = 1U};
             },
                rhino_status_invalid,
                rhino_display_pool_operations,
                1U},
            {[](Statement& list) static {
                 list.operations = {placed(1U)};
                 list.scalars.back().program.count = 1U;
             },
                rhino_status_out_of_range,
                rhino_display_pool_operations,
                0U},
            {[](Statement& list) static { list.pieces.front().radix = 0.0; }, rhino_status_out_of_range, rhino_display_pool_pieces, 0U},
            {[](Statement& list) static { list.formats.front().factor = std::numeric_limits<double>::denorm_min(); }, rhino_status_invalid, rhino_display_pool_formats, 0U},
            {[](Statement& list) static { list.graduations.front().marks.count = 0U; }, rhino_status_out_of_range, rhino_display_pool_graduations, 0U},
            {[](Statement& list) static { list.stops.front().color_components.count = 3U; }, rhino_status_invalid, rhino_display_pool_stops, 0U},
            {[](Statement& list) static {
                 list.styles.resize(3U);
                 list.styles[1].font = 1U;
                 list.styles[2].approach.t1 = nonfinite;
             },
                rhino_status_out_of_range,
                rhino_display_pool_styles,
                1U},
            {[](Statement& list) static { list.styles.front().leave = {.seconds = 0.5, .bounce = 1.0, .rest = 0.001, .easing = rhino_easing_spring}; },
                rhino_status_invalid,
                rhino_display_pool_styles,
                0U},
            {[](Statement& list) static {
                 list.styles.resize(2U);
                 list.alternate = (1U << 31U) + 1U;
             },
                rhino_status_invalid,
                rhino_display_pool_styles,
                0U},
            {[](Statement& list) static {
                 list.styles.resize(2U);
                 list.alternate = list.parts.front().style = 1U;
             },
                rhino_status_out_of_range,
                rhino_display_pool_parts,
                0U},
            {[](Statement& list) static { list.runs.front().kind = rhino_readout_kind_value; }, rhino_status_out_of_range, rhino_display_pool_readout_runs, 0U},
            {[](Statement& list) static { list.rails.front().path.places.count = 3U; }, rhino_status_invalid, rhino_display_pool_rails, 0U},
            {[](Statement& list) static { list.motions.front().spans.count = 4U; }, rhino_status_invalid, rhino_display_pool_motions, 0U},
            {[](Statement& list) static { list.motions.back().kind = rhino_motion_kind_translate; }, rhino_status_invalid, rhino_display_pool_motions, 1U},
            {[](Statement& list) static { list.parts.front().input = {.drag = 1U, .kind = rhino_input_kind_hold}; }, rhino_status_out_of_range, rhino_display_pool_parts, 0U},
            {[](Statement& list) static { list.parts.front().input = {.joins = {.count = 1U}, .places = {.count = 6U}, .kind = rhino_input_kind_enclose}; },
                rhino_status_invalid,
                rhino_display_pool_parts,
                0U},
            {[](Statement& list) static { list.primitives.front().data.path = {.curve = {.degree = 1}, .samples = {.count = 2U}}; }, rhino_status_invalid, rhino_display_pool_primitives, 0U},
            {[](Statement& list) static { list.primitives.back().data.ruler.flags = rhino_ruler_flags_faces_plane; }, rhino_status_invalid, rhino_display_pool_primitives, 1U},
            {[](Statement& list) static { list.parts.front().primitives.count = 1U; }, rhino_status_invalid, rhino_display_pool_primitives, 1U},
            {[](Statement& list) static { list.parts.push_back({.xaxis = list.parts.front().xaxis, .yaxis = list.parts.front().yaxis, .primitives = {.count = 1U}}); }, rhino_status_invalid, rhino_display_pool_primitives, 0U}}));
    CAPTURE(reason, pool, row);
    misstate(stated);
    const auto refused = add(stated.list());
    CHECK(refused.status == reason);
    CHECK(refused.pool == pool);
    CHECK(refused.row == row);
}

TEST_CASE("Text and program rows are taken, measured and read as a model reads them", "[rhino][lists]") {
    const auto path = GENERATE(from_range(test::seeds_of("widgets/lists/display_lists_fuzzer_seed_corpus")));
    CAPTURE(path);
    const auto found = rhino::widgets::violation(test::bytes_of(path)).transform([](rhino::widgets::Mismatch mismatch) static { return magic_enum::enum_name(mismatch); });
    CHECK(found.value_or("") == "");
}

TEST_CASE_METHOD(Display, "A count without rows is refused in its own pool", "[rhino][lists]") {
    const auto pool = GENERATE(from_range(magic_enum::enum_values<rhino_display_pool>()));
    CAPTURE(pool);
    rhino_display_list list{};
    list.scale = 1.0;
    std::span{list.pools}[std::to_underlying(pool)].count = 1U;
    const auto refused = add(list);
    CHECK(refused.status == rhino_status_invalid);
    CHECK(refused.pool == pool);
}

TEST_CASE_METHOD(Display, "A chain of placed parts follows the value its last part reads, and a refused edit leaves it in place", "[rhino][lists]") {
    const auto count = GENERATE(1U, 2U, 65U);
    CAPTURE(count);
    stated.operations = std::views::indices(count) | std::views::transform([](std::uint32_t part) static { return placed(part + 1U); }) | std::ranges::to<std::vector>();
    stated.operations.back() = reads_component;
    stated.primitives = {test::Placed_primitive::point_at({})};
    stated.parts.front().primitives.count = 1U;
    stated.parts.resize(count, {.xaxis = stated.parts.front().xaxis, .yaxis = stated.parts.front().yaxis, .shown = {.constant = 1.0}, .repeat = {.constant = 1.0}});
    std::ranges::for_each(std::views::indices(count), [this](std::uint32_t part) { stated.parts[part].origin.x.program = {.first = part, .count = 1U}; });
    const auto across = [this] {
        const auto box = bounds();
        return std::array{box.min.x, box.max.x};
    };
    const auto set = [this](std::span<const double> values) { return rhino_display_list_values_set(ownership.get(), handle, 0U, values.data(), values.size(), {}); };
    REQUIRE(add(stated.list()).status == rhino_status_done);
    CHECK(across() == std::array{3.25, 3.25});
    REQUIRE(set(std::array{-3.25}) == rhino_status_done);
    CHECK(set(std::array{6.0, 7.0, 8.0, 9.0}) == rhino_status_out_of_range);
    CHECK(set(std::array{6.0, nonfinite}) == rhino_status_invalid);
    stated.operations.back() = placed(0U);
    CHECK(define() == rhino_status_circular);
    CHECK(across() == std::array{-3.25, -3.25});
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
    REQUIRE(define() == rhino_status_done);
    stated.geometries = {nullptr, nullptr};
    CHECK(define() == rhino_status_out_of_range);
    const auto shown = bounds();
    CHECK(std::bit_cast<ON_3dPoint>(shown.min) == held.m_min);
    CHECK(std::bit_cast<ON_3dPoint>(shown.max) == held.m_max);
}
