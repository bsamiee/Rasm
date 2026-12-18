#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/library_session.hpp"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/displays.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto max_index = std::numeric_limits<std::uint32_t>::max();
constexpr auto infinity = std::numeric_limits<double>::infinity();
constexpr auto subnormal = std::numeric_limits<double>::denorm_min();
constexpr auto nonfinite = std::numeric_limits<double>::quiet_NaN();
constexpr rhino_plane xy{.origin = {}, .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0}, .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0}, .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0}, .equation = {0.0, 0.0, 1.0, 0.0}};

// --- [MODELS] --------------------------------------------------------------------------

struct Scene {
    std::array<std::uint16_t, 9> characters{'H', 'e', 'l', 'v', 'e', 't', 'i', 'c', 'a'};
    std::array<rhino_font, 1> fonts{
        {{.family = {.first = 0U, .count = 9U},
            .weight = static_cast<rhino_font_weight>(ON_Font::Weight::Normal),
            .style = static_cast<rhino_font_style>(ON_Font::Style::Upright),
            .stretch = static_cast<rhino_font_stretch>(ON_Font::Stretch::Medium),
            .reserved = 0U}}
    };
    std::array<rhino_style, 1> styles{};
    std::array<rhino_format, 1> formats{[] {
        rhino_format format{};
        format.factor = 2.5;
        format.kind = rhino_format_kind_number;
        format.angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees);
        return format;
    }()};
    std::array<rhino_component, 3> components{};
    std::array<double, 3> values{3.25, -7.5, 14.0};
    std::array<rhino_scalar, 12> scalars{};
    std::array<rhino_rail, 1> rails{[] {
        rhino_rail rail{};
        rail.places = {.first = 0U, .count = 6U};
        rail.degree = 1;
        return rail;
    }()};

    auto list() const -> rhino_display_list;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Display : test::Library_session {
    rhino_refused_row refusal{};
    rhino_handle handle{};
    rhino_display_callbacks callbacks{.on = [](void*, const rhino_display_event*) { return rhino_status_done; }, .released = [](void*) {}, .context = this};

    Display() {
        ON::Begin();
        REQUIRE(opened == rhino_status_done);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto populate(rhino_display_list& list, rhino_display_pool pool, const std::ranges::contiguous_range auto& items) -> void {
    std::span{list.pools}[static_cast<std::size_t>(pool)] = {.data = static_cast<const void*>(std::ranges::data(items)), .count = std::ranges::size(items)};
}

auto part_at(std::uint32_t group = 0U, rhino_range origin_x = {}) -> rhino_part {
    rhino_part part{};
    part.frame = xy;
    part.group = group;
    part.origin.x.program = origin_x;
    part.shown.constant = 1.0;
    part.repeat.constant = 1.0;
    return part;
}

auto reissued(Display& display, const rhino_drawing& bitmap) -> void {
    REQUIRE(rhino_release(display.ownership.get(), display.handle) == rhino_status_done);
    REQUIRE(rhino_drawing_add(display.ownership.get(), &bitmap, &display.handle) == rhino_status_done);
}

auto kept(Display&, const rhino_drawing&) noexcept -> void {}

auto Scene::list() const -> rhino_display_list {
    rhino_display_list spec{};
    spec.scale = 1.75;
    populate(spec, rhino_display_pool_characters, characters);
    populate(spec, rhino_display_pool_fonts, fonts);
    populate(spec, rhino_display_pool_styles, styles);
    populate(spec, rhino_display_pool_formats, formats);
    populate(spec, rhino_display_pool_components, components);
    populate(spec, rhino_display_pool_values, values);
    populate(spec, rhino_display_pool_scalars, scalars);
    populate(spec, rhino_display_pool_rails, rails);
    return spec;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Display, "A nonempty pool without storage reports its own identity", "[rhino][lists]") {
    const auto pool = GENERATE(from_range(magic_enum::enum_values<rhino_display_pool>()));
    CAPTURE(pool);
    rhino_display_list list{};
    list.scale = 1.0;
    std::span{list.pools}[std::to_underlying(pool)].count = 1U;
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == rhino_status_invalid);
    CHECK(refusal.pool == pool);
}

TEST_CASE_METHOD(Display, "A corrupt style reports the first offending row even after a valid prefix", "[rhino][lists]") {
    const auto first = GENERATE(range(0U, 8U));
    CAPTURE(first);
    const Scene scene{};
    auto list = scene.list();
    std::vector<rhino_style> styles(first + 2U);
    styles[first].font = static_cast<std::uint32_t>(scene.fonts.size());
    styles.back().approach.t1 = nonfinite;
    populate(list, rhino_display_pool_styles, styles);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == rhino_status_out_of_range);
    CHECK(refusal.pool == rhino_display_pool_styles);
    CHECK(refusal.row == first);
}

TEST_CASE_METHOD(Display, "Only a live bitmap can supply a shadow after a drawing slot is reused", "[rhino][lists]") {
    const auto [kind, slot, reason] = GENERATE(table<rhino_drawing_kind, auto (*)(Display&, const rhino_drawing&)->void, rhino_status>(
        {{rhino_drawing_kind_bitmap, &kept, rhino_status_done}, {rhino_drawing_kind_path, &kept, rhino_status_mismatched}, {rhino_drawing_kind_bitmap, &reissued, rhino_status_missing}}));
    CAPTURE(kind, slot == &reissued);
    std::uint32_t pixel = 0xFF8000FFU;
    const rhino_drawing bitmap{
        .kind = rhino_drawing_kind_bitmap,
        .reserved = 0U,
        .data = {
            .bitmap = {
                .data = &pixel,
                .length = sizeof(pixel),
                .stride = sizeof(pixel),
                .region = {.x = 0, .y = 0, .width = 1, .height = 1},
                .format = static_cast<rhino_pixel_format>(CRhinoDisplayEngine::PixelFormat::BGRA8),
                .pixel_size = sizeof(pixel),
                .bottom_up = false,
                .reserved = {}
            }
        }
    };
    std::array<rhino_path_segment, 3> segments{};
    std::ranges::for_each(segments, [](auto& segment) { segment.point_count = 1U; });
    segments.front().starts = true;
    segments[1].points[0].x = 1.0;
    segments.back().points[0].y = 1.0;
    segments.back().closes = true;
    const rhino_drawing path{
        .kind = rhino_drawing_kind_path,
        .reserved = 0U,
        .data = {.path = {.segments = segments.data(), .count = segments.size(), .stroke = nullptr, .fill = {.kind = rhino_path_fill_kind_color, .reserved = 0U, .data = {.color = {.argb = pixel}}}}}
    };
    REQUIRE(rhino_drawing_add(ownership.get(), kind == rhino_drawing_kind_path ? &path : &bitmap, &handle) == rhino_status_done);
    Scene scene{};
    scene.styles.front().shadow.image = handle;
    slot(*this, bitmap);
    const auto list = scene.list();
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == reason);
}

TEST_CASE_METHOD(Display, "A placement chain follows its last source and rejects a cycle through the first part", "[rhino][lists]") {
    const auto count = GENERATE(1U, 2U, 7U, 65U);
    CAPTURE(count);
    const Scene scene{};
    auto list = scene.list();
    auto operations = std::views::indices(count) | std::views::transform([count](auto index) {
        return rhino_operation{.constant = 0.0, .ordinate = 0.0, .component = (index + 1U) % count, .axis = 0U, .kind = rhino_operation_kind_placed, .second = 0U};
    }) | std::ranges::to<std::vector>();
    auto parts = std::views::indices(count) | std::views::transform([](auto index) { return part_at(index, {.first = index, .count = 1U}); }) | std::ranges::to<std::vector>();
    populate(list, rhino_display_pool_operations, operations);
    populate(list, rhino_display_pool_parts, parts);
    SECTION("Closing the chain cannot publish a handle") {
        handle.pool = max_index;
        CHECK(rhino_display_list_add(ownership.get(), &list, callbacks, &handle) == rhino_status_circular);
        CHECK(handle.pool == 0U);
    }
    SECTION("The first point follows the last part after an edit") {
        operations.back().kind = rhino_operation_kind_component;
        const std::array points{rhino_primitive{.data = {.point = {}}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U}};
        parts.front().primitives.count = 1U;
        populate(list, rhino_display_pool_primitives, points);
        REQUIRE(rhino_display_list_add(ownership.get(), &list, callbacks, &handle) == rhino_status_done);
        rhino_bounding_box bounds{};
        REQUIRE(rhino_display_list_bounds_read(ownership.get(), handle, &bounds) == rhino_status_done);
        REQUIRE_THAT(bounds.min.x, Catch::Matchers::WithinAbs(scene.values.front(), 0.0));
        const auto moved = -scene.values.front();
        REQUIRE(rhino_display_list_values_set(ownership.get(), handle, 0U, &moved, 1U, {}) == rhino_status_done);
        REQUIRE(rhino_display_list_bounds_read(ownership.get(), handle, &bounds) == rhino_status_done);
        CHECK_THAT(bounds.min.x, Catch::Matchers::WithinAbs(moved, 0.0));
        CHECK_THAT(bounds.max.x, Catch::Matchers::WithinAbs(moved, 0.0));
    }
}

TEST_CASE_METHOD(Display, "Authored part ranges must cover each primitive exactly once in any order", "[rhino][lists]") {
    const auto split = GENERATE(range(1U, 8U));
    const auto [gap, want] = GENERATE(table<int, rhino_status>({{-1, rhino_status_invalid}, {0, rhino_status_done}, {1, rhino_status_invalid}}));
    const auto reversed = GENERATE(false, true);
    CAPTURE(split, gap, reversed);
    const Scene scene{};
    auto list = scene.list();
    std::array<rhino_primitive, 8> primitives{};
    std::ranges::fill(primitives, rhino_primitive{.data = {.point = {}}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U});
    auto first = part_at();
    auto second = part_at(1U);
    first.primitives.count = static_cast<std::uint32_t>(static_cast<int>(split) - gap);
    second.primitives = {.first = split, .count = static_cast<std::uint32_t>(primitives.size()) - split};
    const auto parts = reversed ? std::array{second, first} : std::array{first, second};
    populate(list, rhino_display_pool_primitives, primitives);
    populate(list, rhino_display_pool_parts, parts);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "A retained curve survives changes to the caller's geometry and refusal of a missing slot", "[rhino][lists]") {
    const bool edged = GENERATE(false, true);
    CAPTURE(edged);
    const Scene scene{};
    auto list = scene.list();
    const ON_3dPoint end{5.0, 6.0, 7.0};
    ON_LineCurve line{ON_3dPoint::Origin, end};
    const std::array corners{
        ON_3dPoint::Origin,
        ON_3dPoint{end.x, 0.0, 0.0},
        ON_3dPoint{end.x, end.y, 0.0},
        ON_3dPoint{0.0, end.y, 0.0},
        ON_3dPoint{0.0, 0.0, end.z},
        ON_3dPoint{end.x, 0.0, end.z},
        end,
        ON_3dPoint{0.0, end.y, end.z}
    };
    const std::unique_ptr<ON_Brep> brep{ON_BrepBox(corners.data())};
    REQUIRE(brep != nullptr);
    const ON_Curve& source = edged ? static_cast<const ON_Curve&>(brep->m_E[0]) : line;
    const ON_BoundingBox held = source.BoundingBox();
    std::array<const void*, 1> geometry{static_cast<const ON_Geometry*>(&source)};
    const std::array primitives{rhino_primitive{.data = {.geometry = {}}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_geometry, .reserved = 0U}};
    std::array parts{part_at()};
    parts.front().primitives.count = 1U;
    populate(list, rhino_display_pool_parts, parts);
    populate(list, rhino_display_pool_primitives, primitives);
    populate(list, rhino_display_pool_geometries, geometry);
    REQUIRE(rhino_display_list_add(ownership.get(), &list, callbacks, &handle) == rhino_status_done);
    REQUIRE((edged ? brep->Transform(ON_Xform::TranslationTransformation(17.0, 19.0, 23.0)) : line.SetEndPoint(ON_3dPoint{17.0, 19.0, 23.0})));
    geometry.front() = nullptr;
    REQUIRE(rhino_display_list_define(ownership.get(), handle, &list) == rhino_status_done);
    const std::array<const void*, 2> missing{};
    populate(list, rhino_display_pool_geometries, missing);
    CHECK(rhino_display_list_define(ownership.get(), handle, &list) == rhino_status_out_of_range);
    rhino_bounding_box bounds{};
    REQUIRE(rhino_display_list_bounds_read(ownership.get(), handle, &bounds) == rhino_status_done);
    CHECK(std::bit_cast<ON_3dPoint>(bounds.min) == held.m_min);
    CHECK(std::bit_cast<ON_3dPoint>(bounds.max) == held.m_max);
}

TEST_CASE_METHOD(Display, "A drag distance may end at the last scalar but cannot wrap into the pool", "[rhino][lists]") {
    const Scene scene{};
    const auto size = static_cast<std::uint32_t>(scene.scalars.size());
    const auto [first, count, want] = GENERATE_COPY(table<std::uint32_t, std::uint32_t, rhino_status>(
        {{0U, 0U, rhino_status_done},
            {0U, 1U, rhino_status_done},
            {0U, 2U, rhino_status_invalid},
            {size - 1U, 1U, rhino_status_done},
            {size - 1U, 2U, rhino_status_out_of_range},
            {size, 0U, rhino_status_done},
            {size, 1U, rhino_status_out_of_range},
            {size + 1U, 0U, rhino_status_out_of_range},
            {size - 1U, max_index, rhino_status_out_of_range},
            {max_index, 2U, rhino_status_out_of_range}}));
    CAPTURE(first, count);
    auto list = scene.list();
    const std::array drags{[&] {
        rhino_drag drag{};
        drag.distance = {.first = first, .count = count};
        return drag;
    }()};
    populate(list, rhino_display_pool_drags, drags);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "A component batch must supply exactly one finite value per component", "[rhino][lists]") {
    const Scene scene{};
    auto list = scene.list();
    const auto refused = [&](const std::vector<double>& values) {
        CAPTURE(values);
        populate(list, rhino_display_pool_values, values);
        REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
        CHECK(refusal.pool == rhino_display_pool_values);
        CHECK(refusal.status == rhino_status_invalid);
    };
    SECTION("A batch one value short or one value long") { refused(GENERATE(std::vector{3.25, -7.5}, std::vector{3.25, -7.5, 14.0, 0.0})); }
    SECTION("A nonfinite value names its own row") {
        const auto [values, row] = GENERATE(table<std::vector<double>, std::uint32_t>({{{nonfinite, -7.5, 14.0}, 0U}, {{3.25, infinity, 14.0}, 1U}, {{3.25, -7.5, -infinity}, 2U}}));
        refused(values);
        CHECK(refusal.row == row);
    }
}

TEST_CASE_METHOD(Display, "Alternate palettes require exactly two equal style banks", "[rhino][lists]") {
    const auto [style_count, alternate, want] = GENERATE(
        table<std::size_t, std::uint32_t, rhino_status>({{1U, 0U, rhino_status_done}, {4U, 2U, rhino_status_done}, {3U, 2U, rhino_status_invalid}, {2U, (max_index / 2U) + 2U, rhino_status_invalid}}));
    CAPTURE(style_count, alternate);
    const Scene scene{};
    auto list = scene.list();
    const std::vector<rhino_style> styles(style_count);
    populate(list, rhino_display_pool_styles, styles);
    list.alternate = alternate;
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Alternate styles can reference the primary bank only", "[rhino][lists]") {
    const auto [style, want] = GENERATE(table<std::uint32_t, rhino_status>({{0U, rhino_status_done}, {1U, rhino_status_out_of_range}}));
    CAPTURE(style);
    const Scene scene{};
    auto list = scene.list();
    const std::array<rhino_style, 2> styles{};
    const std::array parts{[&] {
        auto part = part_at();
        part.style = style;
        return part;
    }()};
    list.alternate = 1U;
    populate(list, rhino_display_pool_styles, styles);
    populate(list, rhino_display_pool_parts, parts);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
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
    Scene scene{};
    scene.formats.front().factor = factor;
    scene.formats.front().dimension = dimension;
    const auto list = scene.list();
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Mixed-radix pieces require positive radix and nonnegative padding", "[rhino][lists]") {
    const auto [radix, padding, want] = GENERATE(table<double, std::int32_t, rhino_status>({{12.0, 0, rhino_status_done}, {0.0, 2, rhino_status_out_of_range}, {60.0, -1, rhino_status_invalid}}));
    CAPTURE(radix, padding);
    const Scene scene{};
    auto list = scene.list();
    const std::array pieces{rhino_piece{.radix = radix, .separator = {}, .padding = padding, .reserved = 0U}};
    populate(list, rhino_display_pool_pieces, pieces);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Graduation uses a positive step unless explicit marks are provided", "[rhino][lists]") {
    const auto [step, count, want] = GENERATE(
        table<double, std::uint32_t, rhino_status>({{0.25, 0U, rhino_status_done}, {0.0, 3U, rhino_status_done}, {0.0, 0U, rhino_status_out_of_range}, {1.0, 13U, rhino_status_out_of_range}}));
    CAPTURE(step, count);
    const Scene scene{};
    auto list = scene.list();
    const std::array graduations{rhino_graduation{.step = step, .marks = {.first = 0U, .count = count}, .format = 0U, .reserved = 0U}};
    populate(list, rhino_display_pool_graduations, graduations);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Color component overrides are absent or exactly four HSVA scalars", "[rhino][lists]") {
    const auto [count, want] = GENERATE(table<std::uint32_t, rhino_status>({{0U, rhino_status_done}, {4U, rhino_status_done}, {3U, rhino_status_invalid}, {5U, rhino_status_invalid}}));
    CAPTURE(count);
    const Scene scene{};
    auto list = scene.list();
    const std::array stops{rhino_stop{.position = {}, .color_components = {.first = 0U, .count = count}, .color = {}, .reserved = 0U}};
    populate(list, rhino_display_pool_stops, stops);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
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
    CAPTURE(magic_enum::enum_name(kind), axes, components, spans);
    const Scene scene{};
    auto list = scene.list();
    const std::array motions{[&] {
        rhino_motion motion{};
        motion.plane = xy;
        motion.axes = axes;
        motion.kind = kind;
        motion.components = {.first = 0U, .count = components};
        motion.spans = {.first = 0U, .count = spans};
        return motion;
    }()};
    populate(list, rhino_display_pool_motions, motions);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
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
    const Scene scene{};
    auto list = scene.list();
    const std::array primitives{[&] {
        rhino_primitive primitive{};
        primitive.kind = rhino_primitive_kind_path;
        primitive.data.path = {
            .places = {.first = 0U, .count = places},
            .samples = {.first = 0U, .count = samples},
            .spans = {.first = 0U, .count = spans},
            .degree = degree,
            .start_arrow = 0,
            .end_arrow = 0,
            .flags = {}
        };
        return primitive;
    }()};
    std::array parts{part_at()};
    parts.front().primitives.count = 1U;
    populate(list, rhino_display_pool_parts, parts);
    populate(list, rhino_display_pool_primitives, primitives);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Only a plane-facing ruler needs a valid plane", "[rhino][lists]") {
    const auto [flags, plane, want] = GENERATE(table<rhino_ruler_flags, rhino_plane, rhino_status>(
        {{rhino_ruler_flags_faces_normal, {}, rhino_status_done}, {rhino_ruler_flags_faces_plane, xy, rhino_status_done}, {rhino_ruler_flags_faces_plane, {}, rhino_status_invalid}}));
    CAPTURE(std::to_underlying(flags), plane.xaxis.x);
    const Scene scene{};
    auto list = scene.list();
    const std::array primitives{[&] {
        rhino_primitive primitive{};
        primitive.kind = rhino_primitive_kind_ruler;
        primitive.data.ruler = {
            .plane = plane,
            .drawn_from = {},
            .drawn_to = {},
            .graduations = {},
            .spacing = 5.0,
            .tick_spacing = 3.5,
            .major = 0.0,
            .medium = 0.0,
            .minor = 0.0,
            .reach = 0.0,
            .length = 0.0,
            .strength = 0.0,
            .rail = 0U,
            .label_style = 0U,
            .across = {},
            .minor_width = 0.0,
            .major_reach = 0.0,
            .minor_reach = 0.0,
            .component = {},
            .flags = flags,
            .reserved = 0U
        };
        return primitive;
    }()};
    std::array parts{part_at()};
    parts.front().primitives.count = 1U;
    populate(list, rhino_display_pool_parts, parts);
    populate(list, rhino_display_pool_primitives, primitives);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Scalar program operands name an existing component, part and placed axis", "[rhino][lists]") {
    const auto [operation, want] = GENERATE(table<rhino_operation, rhino_status>(
        {{{.constant = 0.0, .ordinate = 0.0, .component = 0U, .axis = 2U, .kind = rhino_operation_kind_placed, .second = 0U}, rhino_status_done},
            {{.constant = 0.0, .ordinate = 0.0, .component = 0U, .axis = 3U, .kind = rhino_operation_kind_placed, .second = 0U}, rhino_status_invalid},
            {{.constant = 0.0, .ordinate = 0.0, .component = 3U, .axis = 0U, .kind = rhino_operation_kind_component, .second = 0U}, rhino_status_out_of_range},
            {{.constant = 0.0, .ordinate = 0.0, .component = 1U, .axis = 0U, .kind = rhino_operation_kind_state, .second = 0U}, rhino_status_out_of_range}}));
    CAPTURE(operation.kind, operation.component, operation.axis);
    const Scene scene{};
    auto list = scene.list();
    const std::array program{operation};
    const std::array scalars{rhino_scalar{.constant = 0.0, .program = {.first = 0U, .count = 1U}}};
    const std::array parts{part_at()};
    populate(list, rhino_display_pool_operations, program);
    populate(list, rhino_display_pool_scalars, scalars);
    populate(list, rhino_display_pool_parts, parts);
    std::span{list.pools}[rhino_display_pool_rails] = {};
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "A rail with explicit places requires at least two complete points and a positive degree", "[rhino][lists]") {
    const auto [count, degree, want] =
        GENERATE(table<std::uint32_t, std::int32_t, rhino_status>({{6U, 1, rhino_status_done}, {3U, 1, rhino_status_invalid}, {6U, 0, rhino_status_invalid}, {0U, 1, rhino_status_out_of_range}}));
    CAPTURE(count, degree);
    Scene scene{};
    scene.rails.front().places = {.first = 0U, .count = count};
    scene.rails.front().degree = degree;
    const auto list = scene.list();
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Only numeric readouts require a format index", "[rhino][lists]") {
    const auto [kind, format, want] = GENERATE(table<rhino_readout_kind, std::uint32_t, rhino_status>(
        {{rhino_readout_kind_text, max_index, rhino_status_done},
            {rhino_readout_kind_value, 1U, rhino_status_out_of_range},
            {std::bit_cast<rhino_readout_kind>(std::uint16_t{99}), 0U, rhino_status_invalid}}));
    CAPTURE(std::to_underlying(kind), format);
    const Scene scene{};
    auto list = scene.list();
    const std::array runs{rhino_readout_run{
        .value = {}, .unless = {}, .text = {.first = 0U, .count = 3U}, .font = {}, .field = {}, .refused = {}, .accent = {}, .size = {}, .format = format, .kind = kind, .accelerator = 0U
    }};
    populate(list, rhino_display_pool_readout_runs, runs);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "Input kinds validate only the operands used by that gesture", "[rhino][lists]") {
    const auto [input, want] = GENERATE(table<rhino_input, rhino_status>(
        {{{0.0, {}, {}, max_index, max_index, 0U, max_index, {}, rhino_input_kind_press}, rhino_status_done},
            {{0.0, {}, {}, 0U, 3U, 0U, 0U, {}, rhino_input_kind_choose}, rhino_status_out_of_range},
            {{0.0, {}, {}, 1U, 0U, 0U, 0U, {}, rhino_input_kind_hold}, rhino_status_out_of_range},
            {{0.0, {.first = 0U, .count = 1U}, {.first = 0U, .count = 3U}, 0U, 0U, 0U, 0U, {}, rhino_input_kind_enclose}, rhino_status_done},
            {{0.0, {.first = 0U, .count = 1U}, {.first = 0U, .count = 6U}, 0U, 0U, 0U, 0U, {}, rhino_input_kind_enclose}, rhino_status_invalid},
            {{0.0, {}, {}, 0U, 0U, 0U, 1U, {}, rhino_input_kind_carry}, rhino_status_out_of_range}}));
    CAPTURE(input.kind, input.drag, input.component, input.candidate_style, input.joins.count, input.places.count);
    const Scene scene{};
    auto list = scene.list();
    const std::array joins{rhino_join{.when = {}, .component = 2U, .reserved = 0U}};
    const std::array<rhino_drag, 1> drags{};
    const std::array parts{[&] {
        auto part = part_at();
        part.input = input;
        return part;
    }()};
    populate(list, rhino_display_pool_joins, joins);
    populate(list, rhino_display_pool_drags, drags);
    populate(list, rhino_display_pool_parts, parts);
    REQUIRE(rhino_display_list_refusal_read(ownership.get(), &list, &refusal) == rhino_status_done);
    CHECK(refusal.status == want);
}

TEST_CASE_METHOD(Display, "A failed edit leaves the last complete coordinate change visible", "[rhino][lists]") {
    const auto axis = GENERATE(range(0U, 3U));
    const auto value = GENERATE(-11.0, 20.0);
    CAPTURE(axis, value);
    const Scene scene{};
    auto spec = scene.list();
    const auto operations = std::views::indices(3U) | std::views::transform([](auto index) {
        return rhino_operation{.constant = 0.0, .ordinate = 0.0, .component = index, .axis = 0U, .kind = rhino_operation_kind_component, .second = 0U};
    }) | std::ranges::to<std::vector>();
    const std::array primitives{rhino_primitive{
        .data =
            {.point =
                    {.x = {.constant = 0.0, .program = {.first = 0U, .count = 1U}},
                        .y = {.constant = 0.0, .program = {.first = 1U, .count = 1U}},
                        .z = {.constant = 0.0, .program = {.first = 2U, .count = 1U}}}},
        .hatch_pitch = 0.0,
        .hatch_angle = 0.0,
        .fill = {},
        .kind = rhino_primitive_kind_point,
        .reserved = 0U
    }};
    std::array parts{part_at()};
    parts.front().primitives.count = 1U;
    populate(spec, rhino_display_pool_operations, operations);
    populate(spec, rhino_display_pool_primitives, primitives);
    populate(spec, rhino_display_pool_parts, parts);
    REQUIRE(rhino_display_list_add(ownership.get(), &spec, callbacks, &handle) == rhino_status_done);
    REQUIRE(rhino_display_list_values_set(ownership.get(), handle, axis, &value, 1U, {}) == rhino_status_done);
    SECTION("A range crosses the last component") {
        const std::array update{7.0, 8.0};
        CHECK(rhino_display_list_values_set(ownership.get(), handle, 2U, update.data(), update.size(), {}) == rhino_status_out_of_range);
    }
    SECTION("The last coordinate is invalid") {
        const std::array update{6.0, nonfinite};
        CHECK(rhino_display_list_values_set(ownership.get(), handle, 0U, update.data(), update.size(), {}) == rhino_status_invalid);
    }
    SECTION("A replacement has no scale") {
        spec.scale = 0.0;
        CHECK(rhino_display_list_define(ownership.get(), handle, &spec) == rhino_status_out_of_range);
    }
    auto expected = scene.values;
    expected[axis] = value;
    rhino_bounding_box bounds{};
    REQUIRE(rhino_display_list_bounds_read(ownership.get(), handle, &bounds) == rhino_status_done);
    CHECK(std::array{bounds.min.x, bounds.min.y, bounds.min.z} == expected);
    CHECK(std::array{bounds.max.x, bounds.max.y, bounds.max.z} == expected);
}

TEST_CASE("A bounds read resolves a list once after each value edit and reuses that resolve while nothing changes", "[rhino][lists]") {
    const Scene scene{};
    auto spec = scene.list();
    const std::array operations{rhino_operation{.constant = 0.0, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = rhino_operation_kind_component, .second = 0U}};
    const std::array points{rhino_primitive{.data = {.point = {}}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U}};
    std::array parts{part_at(0U, {.first = 0U, .count = 1U})};
    parts.front().primitives.count = 1U;
    populate(spec, rhino_display_pool_operations, operations);
    populate(spec, rhino_display_pool_primitives, points);
    populate(spec, rhino_display_pool_parts, parts);
    constexpr unsigned first_pool = 1U;
    constexpr auto list_pool = first_pool + rhino::viewport::Displays::pool_count;
    const auto editor = std::make_shared<rhino::interactive::scene::Scene>(std::make_shared<rhino::viewport::Displays>(first_pool), list_pool, list_pool + 1U);
    const rhino_display_callbacks callbacks{
        .on = [](void*, const rhino_display_event*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr
    };
    constexpr rhino::interactive::scene::Clock::time_point now{};
    const auto handle = add_list(*editor, spec, callbacks, now);
    REQUIRE(handle.has_value());
    const auto held = editor->lists.find(*handle);
    REQUIRE(held.has_value());
    const auto refreshes = [&list = *held->get()] {
        REQUIRE_FALSE(list.evaluations.empty());
        return list.evaluations.front().refreshes;
    };
    REQUIRE(read_list_bounds(*editor, *handle, now).has_value());
    const auto first = refreshes();
    REQUIRE(read_list_bounds(*editor, *handle, now).has_value());
    CHECK(refreshes() == first);
    const auto moved = -scene.values.front();
    REQUIRE(set_list_values(*editor, *handle, 0U, std::span{&moved, 1U}, {}, now).has_value());
    const auto bounds = read_list_bounds(*editor, *handle, now);
    REQUIRE(bounds.has_value());
    CHECK(refreshes() == first + 1U);
    CHECK_THAT(bounds->min.x, Catch::Matchers::WithinAbs(moved, 0.0));
}
