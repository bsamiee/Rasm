#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <expected>
#include <filesystem>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/interactive/scene/model.hpp"

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t*, std::size_t);

namespace {

using Catch::Generators::from_range;
using Catch::Generators::table;
using Catch::Matchers::RangeEquals;
using rasm::rhino::Refusal;
using rasm::rhino::scene::cast;
using rasm::rhino::scene::prepare_list_parts;
using rasm::rhino::scene::Rows;
using rasm::rhino::scene::text_of;
using rasm::rhino::scene::validate_list_rows;
using rasm::rhino::viewport::Bitmap;
using rasm::rhino::viewport::Image;
using rasm::rhino::viewport::Svg;
using rasm::test::expected_refusal;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr double infinity = std::numeric_limits<double>::infinity();
constexpr double subnormal = std::numeric_limits<double>::denorm_min();
constexpr std::uint32_t max_index = std::numeric_limits<std::uint32_t>::max();
constexpr rasm_rhino_plane xy{
    .origin = {.x = 1.0, .y = -2.0, .z = 3.0},
    .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
    .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
    .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
    .equation = {0.0, 0.0, 1.0, -3.0},
};

// --- [MODELS] --------------------------------------------------------------------------

struct Scene {
    std::array<std::uint16_t, 9> characters{'H', 'e', 'l', 'v', 'e', 't', 'i', 'c', 'a'};
    std::array<rasm_rhino_font, 1> fonts{
        {
            {
                .family = {.first = 0U, .count = 9U},
                .weight = static_cast<rasm_rhino_font_weight>(ON_Font::Weight::Normal),
                .style = static_cast<rasm_rhino_font_style>(ON_Font::Style::Upright),
                .stretch = static_cast<rasm_rhino_font_stretch>(ON_Font::Stretch::Medium),
                .reserved = 0U,
            },
        },
    };
    std::array<rasm_rhino_style, 1> styles{};
    std::array<rasm_rhino_format, 1> formats{
        [] {
            rasm_rhino_format format{};
            format.factor = 2.5;
            format.kind = rasm_rhino_format_kind_number;
            format.angle = static_cast<rasm_rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees);
            return format;
        }(),
    };
    std::array<rasm_rhino_component, 3> components{};
    std::array<double, 3> values{3.25, -7.5, 14.0};
    std::array<rasm_rhino_scalar, 12> scalars{};
    std::array<rasm_rhino_rail, 1> rails{
        [] {
            rasm_rhino_rail rail{};
            rail.places = {.first = 0U, .count = 6U};
            rail.degree = 1;
            return rail;
        }(),
    };

    auto list() const -> rasm_rhino_display_list;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bind(rasm_rhino_display_list& list, rasm_rhino_display_pool pool, const std::ranges::contiguous_range auto& items) -> void {
    std::span{list.pools}[static_cast<std::size_t>(pool)] = {.data = static_cast<const void*>(std::ranges::data(items)), .count = std::ranges::size(items)};
}

auto part_at(std::uint32_t group = 0U) -> rasm_rhino_part {
    rasm_rhino_part part{};
    part.frame = xy;
    part.group = group;
    part.shown.constant = 1.0;
    part.repeat.constant = 1.0;
    return part;
}

auto validate(const rasm_rhino_display_list& list, std::optional<const Rows&> prior = std::nullopt) -> std::expected<Rows, Refusal> {
    const decltype(rasm::rhino::viewport::State::images) images{17U};
    @autoreleasepool {
        if (ON::LibraryStatus() == 0U) {
            ON::Begin();
        }
        return validate_list_rows(images, list, prior);
    }
}

constexpr auto decision = [](const std::expected<Rows, Refusal>& outcome) -> std::expected<void, Refusal> { return outcome.transform([](const Rows&) {}); };

auto Scene::list() const -> rasm_rhino_display_list {
    rasm_rhino_display_list spec{};
    spec.scale = 1.75;
    bind(spec, rasm_rhino_display_pool_characters, characters);
    bind(spec, rasm_rhino_display_pool_fonts, fonts);
    bind(spec, rasm_rhino_display_pool_styles, styles);
    bind(spec, rasm_rhino_display_pool_formats, formats);
    bind(spec, rasm_rhino_display_pool_components, components);
    bind(spec, rasm_rhino_display_pool_values, values);
    bind(spec, rasm_rhino_display_pool_scalars, scalars);
    bind(spec, rasm_rhino_display_pool_rails, rails);
    return spec;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

TEST_CASE("A nullable span describes absence only at zero count in every display pool", "[unit][rhino][lists]") {
    const auto pool = GENERATE(from_range(magic_enum::enum_values<rasm_rhino_display_pool>()));
    CAPTURE(magic_enum::enum_name(pool));
    rasm_rhino_display_list list{};
    list.scale = 2.25;
    REQUIRE(validate(list).has_value());
    std::span{list.pools}[static_cast<std::size_t>(pool)] = {.data = nullptr, .count = 1U};
    CHECK_THAT(validate(list), expected_refusal(Refusal::invalid));
}

TEST_CASE("Display ranges fit exactly through the last element and cannot wrap into the pool", "[unit][rhino][lists]") {
    const auto [first, count, want] = GENERATE(table<std::uint32_t, std::uint32_t, std::expected<void, Refusal>>({
        {0U, 12U, {}},
        {11U, 1U, {}},
        {12U, 0U, {}},
        {12U, 1U, std::unexpected{Refusal::out_of_range}},
        {13U, 0U, std::unexpected{Refusal::out_of_range}},
        {11U, 2U, std::unexpected{Refusal::out_of_range}},
        {max_index, 2U, std::unexpected{Refusal::out_of_range}},
        {1U, max_index, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(first, count);
    const Scene scene{};
    auto list = scene.list();
    const std::array drags{
        [&] {
            rasm_rhino_drag drag{};
            drag.snaps = {.first = first, .count = count};
            return drag;
        }(),
    };
    bind(list, rasm_rhino_display_pool_drags, drags);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Every component has exactly one finite initial value", "[unit][rhino][lists]") {
    const auto [values, want] = GENERATE(table<std::vector<double>, std::expected<void, Refusal>>({
        {{1.5, -2.0, 0.0}, {}},
        {{subnormal, 2.0, 9.0}, {}},
        {{1.0, 2.0}, std::unexpected{Refusal::invalid}},
        {{1.0, 2.0, 3.0, 4.0}, std::unexpected{Refusal::invalid}},
        {{}, std::unexpected{Refusal::invalid}},
        {{1.0, nan, 3.0}, std::unexpected{Refusal::invalid}},
        {{infinity, 2.0, 3.0}, std::unexpected{Refusal::invalid}},
        {{1.0, 2.0, -infinity}, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(values);
    const Scene scene{};
    auto list = scene.list();
    bind(list, rasm_rhino_display_pool_values, values);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Display scale rejects nonpositive and nonfinite values", "[unit][rhino][lists]") {
    const auto [scale, want] = GENERATE(table<double, std::expected<void, Refusal>>({
        {0.125, {}},
        {17.0, {}},
        {0.0, std::unexpected{Refusal::out_of_range}},
        {-1.0, std::unexpected{Refusal::out_of_range}},
        {nan, std::unexpected{Refusal::invalid}},
        {infinity, std::unexpected{Refusal::invalid}},
        {-infinity, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(scale);
    rasm_rhino_display_list list{};
    list.scale = scale;
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Alternate palettes require exactly two equal style banks", "[unit][rhino][lists]") {
    const auto [style_count, alternate, want] = GENERATE(table<std::size_t, std::uint32_t, std::expected<void, Refusal>>({
        {1U, 0U, {}},
        {2U, 1U, {}},
        {4U, 2U, {}},
        {1U, 1U, std::unexpected{Refusal::invalid}},
        {3U, 1U, std::unexpected{Refusal::invalid}},
        {3U, 2U, std::unexpected{Refusal::invalid}},
        {2U, 2147483649U, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(style_count, alternate);
    const Scene scene{};
    auto list = scene.list();
    const std::vector<rasm_rhino_style> styles(style_count);
    bind(list, rasm_rhino_display_pool_styles, styles);
    list.alternate = alternate;
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Alternate styles can reference the primary bank only", "[unit][rhino][lists]") {
    const auto [style, want] = GENERATE(table<std::uint32_t, std::expected<void, Refusal>>({{0U, {}}, {1U, std::unexpected{Refusal::out_of_range}}}));
    CAPTURE(style);
    const Scene scene{};
    auto list = scene.list();
    const std::array<rasm_rhino_style, 2> styles{};
    const std::array parts{
        [&] {
            auto part = part_at();
            part.style = style;
            return part;
        }(),
    };
    list.alternate = 1U;
    bind(list, rasm_rhino_display_pool_styles, styles);
    bind(list, rasm_rhino_display_pool_parts, parts);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Formats accept normal factors and dimensions zero through three only", "[unit][rhino][lists]") {
    const auto [factor, dimension, want] = GENERATE(table<double, std::int32_t, std::expected<void, Refusal>>({
        {2.5, 0, {}},
        {-2.5, 1, {}},
        {1.0, 2, {}},
        {1.0, 3, {}},
        {0.0, 1, std::unexpected{Refusal::invalid}},
        {subnormal, 1, std::unexpected{Refusal::invalid}},
        {-subnormal, 1, std::unexpected{Refusal::invalid}},
        {nan, 1, std::unexpected{Refusal::invalid}},
        {infinity, 1, std::unexpected{Refusal::invalid}},
        {1.0, -1, std::unexpected{Refusal::invalid}},
        {1.0, 4, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(factor, dimension);
    Scene scene{};
    scene.formats.front().factor = factor;
    scene.formats.front().dimension = dimension;
    CHECK(decision(validate(scene.list())) == want);
}

TEST_CASE("Mixed-radix pieces require positive radix and nonnegative padding", "[unit][rhino][lists]") {
    const auto [radix, padding, want] = GENERATE(table<double, std::int32_t, std::expected<void, Refusal>>({
        {60.0, 2, {}},
        {12.0, 0, {}},
        {0.0, 2, std::unexpected{Refusal::out_of_range}},
        {-1.0, 2, std::unexpected{Refusal::out_of_range}},
        {nan, 2, std::unexpected{Refusal::invalid}},
        {infinity, 2, std::unexpected{Refusal::invalid}},
        {60.0, -1, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(radix, padding);
    const Scene scene{};
    auto list = scene.list();
    const std::array pieces{rasm_rhino_piece{.radix = radix, .separator = {}, .padding = padding, .reserved = 0U}};
    bind(list, rasm_rhino_display_pool_pieces, pieces);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Graduation uses a positive step unless explicit marks are provided", "[unit][rhino][lists]") {
    const auto [step, count, want] = GENERATE(table<double, std::uint32_t, std::expected<void, Refusal>>({
        {0.25, 0U, {}},
        {0.0, 3U, {}},
        {-1.0, 3U, {}},
        {0.0, 0U, std::unexpected{Refusal::out_of_range}},
        {-1.0, 0U, std::unexpected{Refusal::out_of_range}},
        {infinity, 0U, std::unexpected{Refusal::invalid}},
        {1.0, 13U, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(step, count);
    const Scene scene{};
    auto list = scene.list();
    const std::array graduations{rasm_rhino_graduation{.step = step, .marks = {.first = 0U, .count = count}, .divisions = 2U, .format = 0U}};
    bind(list, rasm_rhino_display_pool_graduations, graduations);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Color component overrides are absent or exactly four HSVA scalars", "[unit][rhino][lists]") {
    const auto [count, want] = GENERATE(table<std::uint32_t, std::expected<void, Refusal>>({
        {0U, {}},
        {4U, {}},
        {1U, std::unexpected{Refusal::invalid}},
        {3U, std::unexpected{Refusal::invalid}},
        {5U, std::unexpected{Refusal::invalid}},
        {13U, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(count);
    const Scene scene{};
    auto list = scene.list();
    const std::array stops{rasm_rhino_stop{.position = {}, .color_components = {.first = 0U, .count = count}, .color = {}, .reserved = 0U}};
    bind(list, rasm_rhino_display_pool_stops, stops);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Motion axes and spans match named components except for uniform scale", "[unit][rhino][lists]") {
    const auto [kind, axes, components, spans, want] = GENERATE(table<rasm_rhino_motion_kind, std::uint32_t, std::uint32_t, std::uint32_t, std::expected<void, Refusal>>({
        {rasm_rhino_motion_kind_translate, 1U, 1U, 0U, {}},
        {rasm_rhino_motion_kind_translate, 7U, 3U, 6U, {}},
        {rasm_rhino_motion_kind_scale, 7U, 1U, 2U, {}},
        {rasm_rhino_motion_kind_along, 7U, 1U, 0U, {}},
        {rasm_rhino_motion_kind_translate, 8U, 3U, 0U, std::unexpected{Refusal::invalid}},
        {rasm_rhino_motion_kind_translate, 3U, 1U, 0U, std::unexpected{Refusal::invalid}},
        {rasm_rhino_motion_kind_rotate, 7U, 2U, 0U, std::unexpected{Refusal::invalid}},
        {rasm_rhino_motion_kind_scale, 7U, 2U, 0U, std::unexpected{Refusal::invalid}},
        {rasm_rhino_motion_kind_translate, 1U, 1U, 1U, std::unexpected{Refusal::invalid}},
        {rasm_rhino_motion_kind_translate, 1U, 1U, 4U, std::unexpected{Refusal::invalid}},
        {rasm_rhino_motion_kind_translate, 1U, 4U, 0U, std::unexpected{Refusal::out_of_range}},
        {rasm_rhino_motion_kind_along, 1U, 0U, 0U, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(magic_enum::enum_name(kind), axes, components, spans);
    const Scene scene{};
    auto list = scene.list();
    const std::array motions{
        [&] {
            rasm_rhino_motion motion{};
            motion.plane = xy;
            motion.axes = axes;
            motion.kind = kind;
            motion.components = {.first = 0U, .count = components};
            motion.spans = {.first = 0U, .count = spans};
            return motion;
        }(),
    };
    bind(list, rasm_rhino_display_pool_motions, motions);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("A path has either control places or samples with four span scalars", "[unit][rhino][lists]") {
    const auto [places, samples, spans, degree, want] = GENERATE(table<std::uint32_t, std::uint32_t, std::uint32_t, std::int32_t, std::expected<void, Refusal>>({
        {6U, 0U, 0U, 1, {}},
        {0U, 2U, 4U, 1, {}},
        {6U, 2U, 4U, 1, std::unexpected{Refusal::invalid}},
        {0U, 1U, 4U, 1, std::unexpected{Refusal::invalid}},
        {0U, 2U, 0U, 1, std::unexpected{Refusal::invalid}},
        {0U, 2U, 2U, 1, std::unexpected{Refusal::invalid}},
        {3U, 0U, 0U, 1, std::unexpected{Refusal::invalid}},
        {7U, 0U, 0U, 1, std::unexpected{Refusal::invalid}},
        {6U, 0U, 0U, 0, std::unexpected{Refusal::invalid}},
        {0U, 2U, 4U, 0, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(places, samples, spans, degree);
    const Scene scene{};
    auto list = scene.list();
    const std::array primitives{
        [&] {
            rasm_rhino_primitive primitive{};
            primitive.kind = rasm_rhino_primitive_kind_path;
            primitive.data.path = {
                .places = {.first = 0U, .count = places},
                .samples = {.first = 0U, .count = samples},
                .spans = {.first = 0U, .count = spans},
                .degree = degree,
                .start_arrow = 0,
                .end_arrow = 0,
                .flags = {},
            };
            return primitive;
        }(),
    };
    bind(list, rasm_rhino_display_pool_primitives, primitives);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Shape sweep grid permits no lines or multiple lines but not one", "[unit][rhino][lists]") {
    const auto [latitudes, longitudes, lat_highlight, lon_highlight, want] = GENERATE(table<std::int32_t, std::int32_t, std::int32_t, std::int32_t, std::expected<void, Refusal>>({
        {0, 0, 0, 0, {}},
        {2, 3, 1, 2, {}},
        {1, 3, 0, 0, std::unexpected{Refusal::invalid}},
        {2, 1, 0, 0, std::unexpected{Refusal::invalid}},
        {-1, 0, 0, 0, std::unexpected{Refusal::invalid}},
        {0, -1, 0, 0, std::unexpected{Refusal::invalid}},
        {2, 2, -1, 0, std::unexpected{Refusal::invalid}},
        {2, 2, 0, -1, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(latitudes, longitudes, lat_highlight, lon_highlight);
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    const std::array primitives{
        [&] {
            rasm_rhino_primitive primitive{};
            primitive.kind = rasm_rhino_primitive_kind_shape;
            primitive.data.shape = {
                .unit = {},
                .sweep = {.horizontal = {}, .vertical = {}, .latitudes = latitudes, .longitudes = longitudes, .latitude_highlight = lat_highlight, .longitude_highlight = lon_highlight},
                .kind = {},
                .flags = {},
            };
            return primitive;
        }(),
    };
    bind(list, rasm_rhino_display_pool_primitives, primitives);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Ruler faces-plane orientation alone requires a valid plane", "[unit][rhino][lists]") {
    const auto [flags, plane, want] = GENERATE(table<rasm_rhino_ruler_flags, rasm_rhino_plane, std::expected<void, Refusal>>({
        {rasm_rhino_ruler_flags_none, {}, {}},
        {rasm_rhino_ruler_flags_faces_normal, {}, {}},
        {rasm_rhino_ruler_flags_faces_plane, xy, {}},
        {rasm_rhino_ruler_flags_faces_plane, {}, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(magic_enum::enum_name(flags), plane.xaxis.x);
    const Scene scene{};
    auto list = scene.list();
    const std::array primitives{
        [&] {
            rasm_rhino_primitive primitive{};
            primitive.kind = rasm_rhino_primitive_kind_ruler;
            primitive.data.ruler = {
                .plane = plane,
                .drawn_from = {},
                .drawn_to = {},
                .graduations = {},
                .spacing = 5.0,
                .major = 0.0,
                .medium = 0.0,
                .minor = 0.0,
                .rail = 0U,
                .label_style = 0U,
                .flags = flags,
                .reserved = 0U,
            };
            return primitive;
        }(),
    };
    bind(list, rasm_rhino_display_pool_primitives, primitives);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Projection geometry is accepted as a viewport but cannot be drawn as a primitive", "[unit][rhino][lists]") {
    ON::Begin();
    const ON_Viewport viewport;
    const std::array<const void*, 1> geometry{&viewport};
    const Scene scene{};
    auto list = scene.list();
    bind(list, rasm_rhino_display_pool_geometries, geometry);
    const std::array parts{
        [] {
            auto part = part_at();
            part.projection = {.first = 0U, .count = 1U};
            return part;
        }(),
    };
    bind(list, rasm_rhino_display_pool_parts, parts);
    const auto accepted = validate(list).and_then(prepare_list_parts);
    REQUIRE(accepted.has_value());
    REQUIRE(accepted->facts.front().projection.has_value());
    const std::array primitives{
        [] {
            rasm_rhino_primitive primitive{};
            primitive.kind = rasm_rhino_primitive_kind_geometry;
            return primitive;
        }(),
    };
    bind(list, rasm_rhino_display_pool_primitives, primitives);
    CHECK_THAT(validate(list), expected_refusal(Refusal::unsupported));
}

TEST_CASE("Shadow references accept a bitmap, not an SVG or retired image handle", "[unit][rhino][lists]") {
    const auto [svg, retired, want] = GENERATE(table<bool, bool, std::expected<void, Refusal>>({
        {false, false, {}},
        {true, false, std::unexpected{Refusal::mismatched}},
        {false, true, std::unexpected{Refusal::missing}},
    }));
    CAPTURE(svg, retired);
    ON::Begin();
    decltype(rasm::rhino::viewport::State::images) images{17U};
    const auto handle = images.add([svg](rasm_rhino_handle) -> std::expected<Image, Refusal> { return svg ? Image{Svg{.text = ON_wString{L"<svg/>"}}} : Image{Bitmap{}}; });
    REQUIRE(handle.has_value());
    const bool configured = !retired || images.remove(*handle).has_value();
    REQUIRE(configured);
    Scene scene{};
    scene.styles.front().shadow.image = *handle;
    @autoreleasepool {
        CHECK(decision(validate_list_rows(images, scene.list(), std::nullopt)) == want);
    }
}

TEST_CASE("A null replacement geometry retains its prior slot and not its former caller's mutable object", "[unit][rhino][lists]") {
    ON::Begin();
    ON_LineCurve source{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{5.0, 6.0, 7.0}};
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    const std::array<const void*, 1> geometry{&source};
    bind(list, rasm_rhino_display_pool_geometries, geometry);
    const auto first = validate(list);
    REQUIRE(first.has_value());
    REQUIRE(source.SetEndPoint(ON_3dPoint{9.0, 8.0, 7.0}));
    const std::array<const void*, 1> retained{nullptr};
    bind(list, rasm_rhino_display_pool_geometries, retained);
    const auto carried = validate(list, *first);
    REQUIRE(carried.has_value());
    const auto curve = cast<ON_Curve>(carried->geometries.front());
    REQUIRE(curve.has_value());
    CHECK(curve->get().PointAtEnd() == ON_3dPoint{5.0, 6.0, 7.0});
    CHECK_THAT(validate(list), expected_refusal(Refusal::out_of_range));
    const std::array<const void*, 2> oversized{nullptr, nullptr};
    bind(list, rasm_rhino_display_pool_geometries, oversized);
    CHECK_THAT(validate(list, *first), expected_refusal(Refusal::out_of_range));
}

TEST_CASE("UTF-16 references preserve supplementary code points, repeated text and empty text", "[unit][rhino][lists]") {
    const std::array<std::uint16_t, 5> chars{0x41U, 0xD83DU, 0xDE00U, 0x03A9U, 0x5AU};
    const std::array ranges{
        rasm_rhino_range{.first = 1U, .count = 3U},
        rasm_rhino_range{.first = 1U, .count = 3U},
        rasm_rhino_range{.first = 5U, .count = 0U},
        rasm_rhino_range{.first = 4U, .count = 1U},
    };
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    list.singular = {.first = 0U, .count = 1U};
    list.plural = {.first = 1U, .count = 3U};
    bind(list, rasm_rhino_display_pool_characters, chars);
    bind(list, rasm_rhino_display_pool_texts, ranges);
    const auto rows = validate(list);
    REQUIRE(rows.has_value());
    CHECK(std::wstring_view{static_cast<const wchar_t*>(text_of(*rows, list.singular))} == L"A");
    CHECK(std::wstring_view{static_cast<const wchar_t*>(text_of(*rows, list.plural))} == L"\U0001F600\u03A9");
    CHECK(std::wstring_view{static_cast<const wchar_t*>(text_of(*rows, {.first = 4U, .count = 1U}))} == L"Z");
    CHECK(text_of(*rows, {.first = 5U, .count = 0U}).IsEmpty());
    CHECK(std::wstring_view{static_cast<const wchar_t*>(text_of(*rows, ranges[1]))} == L"\U0001F600\u03A9");
    CHECK(text_of(*rows, ranges[2]).IsEmpty());
}

TEST_CASE("Every interned character reference must be within the character pool before widening", "[unit][rhino][lists]") {
    const auto range =
        GENERATE(rasm_rhino_range{.first = 4U, .count = 0U}, rasm_rhino_range{.first = 3U, .count = 1U}, rasm_rhino_range{.first = 2U, .count = 2U}, rasm_rhino_range{.first = max_index, .count = 2U});
    CAPTURE(range.first, range.count);
    const std::array<std::uint16_t, 3> chars{'A', 'B', 'C'};
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    list.plural = range;
    bind(list, rasm_rhino_display_pool_characters, chars);
    CHECK_THAT(validate(list), expected_refusal(Refusal::out_of_range));
}

TEST_CASE("Scalar programs reject underflow, leftover operands, unknown opcodes and invalid references", "[unit][rhino][lists]") {
    const rasm_rhino_operation literal{.constant = 7.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U};
    const rasm_rhino_operation add{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U};
    const auto [program, want] = GENERATE_COPY(table<std::vector<rasm_rhino_operation>, std::expected<void, Refusal>>({
        {{literal}, {}},
        {{literal, literal, add}, {}},
        {{add}, std::unexpected{Refusal::invalid}},
        {{literal, add}, std::unexpected{Refusal::invalid}},
        {{literal, literal}, std::unexpected{Refusal::invalid}},
        {{{.constant = 0.0, .component = 0U, .axis = 0U, .kind = std::bit_cast<rasm_rhino_operation_kind>(99U), .reserved = 0U}}, std::unexpected{Refusal::invalid}},
        {{{.constant = 0.0, .component = 3U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U}}, std::unexpected{Refusal::out_of_range}},
        {{{.constant = 0.0, .component = 0U, .axis = 3U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U}}, std::unexpected{Refusal::invalid}},
        {{{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_state, .reserved = 0U}}, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(program.size(), std::to_underlying(program.front().kind), program.front().component, program.front().axis);
    const Scene scene{};
    auto list = scene.list();
    const std::array scalars{rasm_rhino_scalar{.constant = 0.0, .program = {.first = 0U, .count = static_cast<std::uint32_t>(program.size())}}};
    bind(list, rasm_rhino_display_pool_operations, program);
    bind(list, rasm_rhino_display_pool_scalars, scalars);
    std::span{list.pools}[rasm_rhino_display_pool_rails] = {};
    const auto rows = validate(list);
    REQUIRE(rows.has_value());
    CHECK(decision(prepare_list_parts(*rows)) == want);
}

TEST_CASE("Dependencies place sources before downstream parts and propagate reads without duplicates", "[unit][rhino][lists]") {
    const Scene scene{};
    auto list = scene.list();
    const std::array operations{
        rasm_rhino_operation{.constant = 0.0, .component = 2U, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 1U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 1U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 2U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_add, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_initial, .reserved = 0U},
    };
    const std::array parts{
        [] {
            auto part = part_at(0U);
            part.origin.x.program = {.first = 0U, .count = 3U};
            part.origin.y.program = {.first = 0U, .count = 3U};
            return part;
        }(),
        [] {
            auto part = part_at(1U);
            part.origin.x.program = {.first = 3U, .count = 5U};
            part.input.kind = rasm_rhino_input_kind_choose;
            part.input.component = 2U;
            return part;
        }(),
        [] {
            auto part = part_at(2U);
            part.origin.y.program = {.first = 8U, .count = 1U};
            return part;
        }(),
    };
    bind(list, rasm_rhino_display_pool_operations, operations);
    bind(list, rasm_rhino_display_pool_parts, parts);
    const auto prepared = validate(list).and_then(prepare_list_parts);
    REQUIRE(prepared.has_value());
    CHECK_THAT(prepared->order, RangeEquals(std::array{2U, 0U, 1U}));
    REQUIRE(prepared->facts.size() == 3U);
    CHECK_THAT(prepared->facts[0].reads, RangeEquals(std::array{0U, 1U}));
    CHECK_THAT(prepared->facts[1].reads, RangeEquals(std::array{0U, 1U, 2U}));
    CHECK_THAT(prepared->facts[2].reads, RangeEquals(std::array{0U}));
    CHECK_THAT(prepared->facts[1].writes, RangeEquals(std::array{2U}));
}

TEST_CASE("Self references and mutual dependencies have no topological order", "[unit][rhino][lists]") {
    const auto [first_source, second_source] = GENERATE(table<std::uint32_t, std::uint32_t>({{0U, 0U}, {1U, 0U}, {1U, 1U}}));
    CAPTURE(first_source, second_source);
    const Scene scene{};
    auto list = scene.list();
    const std::array operations{
        rasm_rhino_operation{.constant = 0.0, .component = first_source, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = second_source, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U},
    };
    const std::array parts{
        [] {
            auto part = part_at();
            part.origin.x.program = {.first = 0U, .count = 1U};
            return part;
        }(),
        [] {
            auto part = part_at(1U);
            part.origin.x.program = {.first = 1U, .count = 1U};
            return part;
        }(),
    };
    bind(list, rasm_rhino_display_pool_operations, operations);
    bind(list, rasm_rhino_display_pool_parts, parts);
    const auto rows = validate(list);
    REQUIRE(rows.has_value());
    CHECK_THAT(prepare_list_parts(*rows), expected_refusal(Refusal::invalid));
}

TEST_CASE("Primitive owners follow their authored ranges, independent of part order", "[unit][rhino][lists]") {
    const auto [first, second, want] = GENERATE(table<rasm_rhino_range, rasm_rhino_range, std::optional<std::array<std::uint32_t, 3>>>({
        {{.first = 0U, .count = 1U}, {.first = 1U, .count = 2U}, std::array<std::uint32_t, 3>{0U, 1U, 1U}},
        {{.first = 2U, .count = 1U}, {.first = 0U, .count = 2U}, std::array<std::uint32_t, 3>{1U, 1U, 0U}},
        {{.first = 0U, .count = 0U}, {.first = 0U, .count = 3U}, std::array<std::uint32_t, 3>{1U, 1U, 1U}},
        {{.first = 0U, .count = 1U}, {.first = 2U, .count = 1U}, std::nullopt},
        {{.first = 0U, .count = 2U}, {.first = 1U, .count = 2U}, std::nullopt},
        {{.first = 0U, .count = 1U}, {.first = 1U, .count = 1U}, std::nullopt},
    }));
    CAPTURE(first.first, first.count, second.first, second.count);
    const Scene scene{};
    auto list = scene.list();
    const auto primitives = std::array{
        rasm_rhino_primitive{.data = {.point = {}}, .fill = {}, .kind = rasm_rhino_primitive_kind_point, .reserved = 0U},
        rasm_rhino_primitive{.data = {.point = {}}, .fill = {}, .kind = rasm_rhino_primitive_kind_point, .reserved = 0U},
        rasm_rhino_primitive{.data = {.point = {}}, .fill = {}, .kind = rasm_rhino_primitive_kind_point, .reserved = 0U},
    };
    const auto parts = [&] {
        auto first_part = part_at();
        auto second_part = part_at(1U);
        first_part.primitives = first;
        second_part.primitives = second;
        return std::array{first_part, second_part};
    }();
    bind(list, rasm_rhino_display_pool_primitives, primitives);
    bind(list, rasm_rhino_display_pool_parts, parts);
    auto rows = validate(list);
    REQUIRE(rows.has_value());
    const auto actual = prepare_list_parts(std::move(*rows)).transform([](Rows prepared) { return std::move(prepared.owners); });
    const auto expected =
        want ? std::expected<std::vector<std::uint32_t>, Refusal>{std::ranges::to<std::vector>(*want)} : std::expected<std::vector<std::uint32_t>, Refusal>{std::unexpect, Refusal::invalid};
    CAPTURE(actual, expected);
    const bool matched = actual == expected;
    CHECK(matched);
}

TEST_CASE("A component rest range is absent or selects one scalar", "[unit][rhino][lists]") {
    const auto [rest, want] = GENERATE(table<rasm_rhino_range, std::expected<void, Refusal>>({
        {{0U, 0U}, {}},
        {{11U, 1U}, {}},
        {{0U, 2U}, std::unexpected{Refusal::invalid}},
        {{12U, 1U}, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(rest.first, rest.count);
    Scene scene{};
    scene.components.front().rest = rest;
    CHECK(decision(validate(scene.list())) == want);
}

TEST_CASE("A rail with explicit places requires at least two complete points and a positive degree", "[unit][rhino][lists]") {
    const auto [count, degree, want] = GENERATE(table<std::uint32_t, std::int32_t, std::expected<void, Refusal>>({
        {6U, 1, {}},
        {9U, 2, {}},
        {3U, 1, std::unexpected{Refusal::invalid}},
        {7U, 1, std::unexpected{Refusal::invalid}},
        {6U, 0, std::unexpected{Refusal::invalid}},
        {0U, 1, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(count, degree);
    Scene scene{};
    scene.rails.front().places = {.first = 0U, .count = count};
    scene.rails.front().degree = degree;
    CHECK(decision(validate(scene.list())) == want);
}

TEST_CASE("A readout format index is required by value runs but not literal text", "[unit][rhino][lists]") {
    const auto [kind, format, want] = GENERATE(table<rasm_rhino_readout_kind, std::uint32_t, std::expected<void, Refusal>>({
        {rasm_rhino_readout_kind_value, 0U, {}},
        {rasm_rhino_readout_kind_text, max_index, {}},
        {rasm_rhino_readout_kind_displacement, max_index, {}},
        {rasm_rhino_readout_kind_value, 1U, std::unexpected{Refusal::out_of_range}},
        {std::bit_cast<rasm_rhino_readout_kind>(99U), 0U, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(std::to_underlying(kind), format);
    const Scene scene{};
    auto list = scene.list();
    const std::array runs{rasm_rhino_readout_run{.value = {}, .text = {.first = 0U, .count = 3U}, .format = format, .kind = kind}};
    bind(list, rasm_rhino_display_pool_readout_runs, runs);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("Input kinds validate only the operands used by that gesture", "[unit][rhino][lists]") {
    const auto [input, want] = GENERATE(table<rasm_rhino_input, std::expected<void, Refusal>>({
        {{0.0, {}, {}, max_index, max_index, 0U, max_index, {}, rasm_rhino_input_kind_press}, {}},
        {{0.0, {}, {}, 0U, 2U, 0U, 0U, {}, rasm_rhino_input_kind_choose}, {}},
        {{0.0, {}, {}, 0U, 3U, 0U, 0U, {}, rasm_rhino_input_kind_choose}, std::unexpected{Refusal::out_of_range}},
        {{0.0, {}, {}, 0U, 0U, 0U, 0U, {}, rasm_rhino_input_kind_hold}, {}},
        {{0.0, {}, {}, 1U, 0U, 0U, 0U, {}, rasm_rhino_input_kind_hold}, std::unexpected{Refusal::out_of_range}},
        {{0.0, {.first = 0U, .count = 1U}, {.first = 0U, .count = 3U}, 0U, 0U, 0U, 0U, {}, rasm_rhino_input_kind_enclose}, {}},
        {{0.0, {.first = 0U, .count = 1U}, {.first = 0U, .count = 6U}, 0U, 0U, 0U, 0U, {}, rasm_rhino_input_kind_enclose}, std::unexpected{Refusal::invalid}},
        {{0.0, {}, {}, 0U, 0U, 0U, 1U, {}, rasm_rhino_input_kind_carry}, std::unexpected{Refusal::out_of_range}},
    }));
    CAPTURE(input.kind, input.drag, input.component, input.candidate_style, input.joins.count, input.places.count);
    const Scene scene{};
    auto list = scene.list();
    const std::array joins{rasm_rhino_join{.when = {}, .component = 2U, .reserved = 0U}};
    const std::array<rasm_rhino_drag, 1> drags{};
    const std::array parts{
        [&] {
            auto part = part_at();
            part.input = input;
            return part;
        }(),
    };
    bind(list, rasm_rhino_display_pool_joins, joins);
    bind(list, rasm_rhino_display_pool_drags, drags);
    bind(list, rasm_rhino_display_pool_parts, parts);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("A drawn cell needs two components while a list cell needs one", "[unit][rhino][lists]") {
    const auto [kind, component, want] = GENERATE(table<rasm_rhino_cell_kind, std::uint32_t, std::expected<void, Refusal>>({
        {rasm_rhino_cell_kind_drawn, 1U, {}},
        {rasm_rhino_cell_kind_drawn, 2U, std::unexpected{Refusal::out_of_range}},
        {rasm_rhino_cell_kind_list, 2U, {}},
        {rasm_rhino_cell_kind_list, 3U, std::unexpected{Refusal::out_of_range}},
        {rasm_rhino_cell_kind_row, max_index, {}},
        {std::bit_cast<rasm_rhino_cell_kind>(99U), 0U, std::unexpected{Refusal::invalid}},
    }));
    CAPTURE(std::to_underlying(kind), component);
    const Scene scene{};
    auto list = scene.list();
    const std::array<rasm_rhino_panel, 1> panels{};
    const std::array cells{
        [&] {
            rasm_rhino_cell cell{};
            cell.kind = kind;
            cell.component = component;
            return cell;
        }(),
    };
    bind(list, rasm_rhino_display_pool_cells, cells);
    bind(list, rasm_rhino_display_pool_panels, panels);
    CHECK(decision(validate(list)) == want);
}

TEST_CASE("A program referencing a screen part cannot place a model part", "[unit][rhino][lists]") {
    const auto [frame_kind, want] = GENERATE(table<rasm_rhino_frame_kind, std::expected<void, Refusal>>({
        {rasm_rhino_frame_kind_model, std::unexpected{Refusal::invalid}},
        {rasm_rhino_frame_kind_screen, {}},
    }));
    CAPTURE(magic_enum::enum_name(frame_kind));
    const Scene scene{};
    auto list = scene.list();
    const std::array operations{rasm_rhino_operation{.constant = 0.0, .component = 1U, .axis = 0U, .kind = rasm_rhino_operation_kind_placed, .reserved = 0U}};
    const std::array parts{
        [&] {
            auto part = part_at();
            part.frame_kind = frame_kind;
            part.origin.x.program = {.first = 0U, .count = 1U};
            return part;
        }(),
        [] {
            auto part = part_at(1U);
            part.frame_kind = rasm_rhino_frame_kind_screen;
            return part;
        }(),
    };
    bind(list, rasm_rhino_display_pool_operations, operations);
    bind(list, rasm_rhino_display_pool_parts, parts);
    const auto rows = validate(list);
    REQUIRE(rows.has_value());
    CHECK(decision(prepare_list_parts(*rows)) == want);
}

TEST_CASE("Display value updates and refused redefinitions preserve unrelated coordinates in the public bounds", "[abi][rhino][lists][host]") {
    ON::Begin();
    constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
    rasm_rhino_session* raw = nullptr;
    REQUIRE(rasm_rhino_open(RASM_RHINO_INTERFACE_DIGEST, product, &raw) == rasm_rhino_status_done);
    const std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> owner{raw};
    REQUIRE(owner != nullptr);
    const Scene scene{};
    auto spec = scene.list();
    const std::array operations{
        rasm_rhino_operation{.constant = 0.0, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 1U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
        rasm_rhino_operation{.constant = 0.0, .component = 2U, .axis = 0U, .kind = rasm_rhino_operation_kind_component, .reserved = 0U},
    };
    const std::array primitives{
        rasm_rhino_primitive{
            .data =
                {
                    .point =
                        {
                            .x = {.constant = 0.0, .program = {.first = 0U, .count = 1U}},
                            .y = {.constant = 0.0, .program = {.first = 1U, .count = 1U}},
                            .z = {.constant = 0.0, .program = {.first = 2U, .count = 1U}},
                        },
                },
            .fill = {},
            .kind = rasm_rhino_primitive_kind_point,
            .reserved = 0U,
        },
        rasm_rhino_primitive{
            .data =
                {
                    .point =
                        {
                            .x = {.constant = 10.0, .program = {}},
                            .y = {.constant = -8.0, .program = {}},
                            .z = {.constant = 5.0, .program = {}},
                        },
                },
            .fill = {},
            .kind = rasm_rhino_primitive_kind_point,
            .reserved = 0U,
        },
    };
    const std::array parts{
        [] {
            auto part = part_at();
            part.primitives = {.first = 0U, .count = 2U};
            return part;
        }(),
    };
    bind(spec, rasm_rhino_display_pool_operations, operations);
    bind(spec, rasm_rhino_display_pool_primitives, primitives);
    bind(spec, rasm_rhino_display_pool_parts, parts);
    const rasm_rhino_display_callbacks callbacks{
        .on = [](void*, const rasm_rhino_display_event*) { return rasm_rhino_status_done; },
        .released = [](void*) {},
        .context = nullptr,
    };
    rasm_rhino_handle handle{};
    REQUIRE(rasm_rhino_display_list_add(raw, &spec, callbacks, &handle) == rasm_rhino_status_done);
    const auto extents = [&] {
        rasm_rhino_bounding_box bounds{};
        REQUIRE(rasm_rhino_display_list_bounds_read(raw, handle, &bounds) == rasm_rhino_status_done);
        return std::array{bounds.min.x, bounds.min.y, bounds.min.z, bounds.max.x, bounds.max.y, bounds.max.z};
    };
    CHECK(extents() == std::array{3.25, -8.0, 5.0, 10.0, -7.5, 14.0});
    const std::array update{-11.0, 20.0};
    REQUIRE(rasm_rhino_display_list_values_set(raw, handle, 1U, update.data(), update.size(), {}) == rasm_rhino_status_done);
    const std::array changed{3.25, -11.0, 5.0, 10.0, -8.0, 20.0};
    CHECK(extents() == changed);
    CHECK(rasm_rhino_display_list_values_set(raw, handle, 2U, update.data(), update.size(), {}) == rasm_rhino_status_out_of_range);
    CHECK(extents() == changed);
    const std::array invalid{6.0, std::numeric_limits<double>::quiet_NaN()};
    CHECK(rasm_rhino_display_list_values_set(raw, handle, 0U, invalid.data(), invalid.size(), {}) == rasm_rhino_status_invalid);
    CHECK(extents() == changed);
    spec.scale = 0.0;
    CHECK(rasm_rhino_display_list_define(raw, handle, &spec) == rasm_rhino_status_out_of_range);
    CHECK(extents() == changed);
}

TEST_CASE("Checked-in display validation fuzz seeds replay in filename order", "[unit][rhino][lists][replay]") {
    const auto corpus = std::filesystem::path{RASM_LIST_VALIDATION_SEED_CORPUS};
    auto paths = std::filesystem::directory_iterator{corpus} | std::views::filter([](const auto& entry) { return entry.is_regular_file(); }) | std::views::transform([](const auto& entry) {
        return entry.path();
    }) | std::ranges::to<std::vector>();
    REQUIRE_FALSE(paths.empty());
    std::ranges::sort(paths);
    std::ranges::for_each(paths, [](const std::filesystem::path& path) static {
        INFO(path.filename().string());
        std::unique_ptr<std::FILE, decltype(&std::fclose)> file{std::fopen(path.c_str(), "rb"), &std::fclose};
        REQUIRE(file != nullptr);
        const auto size = std::filesystem::file_size(path);
        REQUIRE(size > 0U);
        const auto bytes = std::views::indices(static_cast<std::size_t>(size)) | std::views::transform([&file](std::size_t) {
            const int byte = std::fgetc(file.get());
            REQUIRE(byte != EOF);
            return static_cast<std::uint8_t>(byte);
        }) | std::ranges::to<std::vector>();
        REQUIRE(std::fgetc(file.get()) == EOF);
        REQUIRE(std::ferror(file.get()) == 0);
        REQUIRE(std::feof(file.get()) != 0);
        REQUIRE(std::fclose(file.release()) == 0);
        CHECK(LLVMFuzzerTestOneInput(bytes.data(), bytes.size()) == 0);
    });
}

}
