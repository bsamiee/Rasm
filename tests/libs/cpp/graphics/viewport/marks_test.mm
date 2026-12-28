#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/viewport/marks.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

auto laid(const Image& image, float unit) -> viewport_marks {
    return {
        .camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = 1}, .jitter = {}},
        .frame = {.origin = {}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
        .paper = viewport_paper_plane,
        .unit = unit,
        .least = 0,
        .growth = 2,
        .steps = std::numeric_limits<float>::infinity(),
        .aspect = 0.2F,
        .sharpness = 0,
        .softness = 0,
        .weights = {.x = 1, .y = 0, .z = 0},
        .tone = {1, 0},
        .gamma = 1,
        .ground = {},
        .outline = {},
        .outline_width = 0,
        .reach = std::numeric_limits<float>::infinity(),
        .count = 1,
        .seed = 3
    };
}

auto lines(hatch_family family) -> viewport_mark { return {.family = family, .ink = {1, 1, 1, 1}, .material = viewport_every_surface, .cut = viewport_every_surface, .lines = {}, .repeats = {}}; }

auto mean(const std::vector<std::array<float, 4>>& pixels) -> double {
    return std::transform_reduce(pixels.begin(), pixels.end(), 0.0, std::plus{}, [](const auto& texel) static { return static_cast<double>(texel[3]); }) / static_cast<double>(pixels.size());
}

auto flat(const Image& image) -> id<MTLTexture> {
    return Surface{.image = image}.positions([](float, float) static { return -10.0F; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A pattern leaves the ink its lines, dashes and dots state, seen close or from afar", "[gpu]") {
    constexpr auto quarter = std::numbers::pi / 4;
    const auto [family, share] = GENERATE(table<hatch_family, double>(
        {{{.spacing = 1, .marks = {.width = 0.25F}}, 0.25},
            {{.angle = 0.4F, .spacing = 1, .shift = 0.5F, .marks = {.width = 0.4F}, .dashes = 2, .lengths = {3, -1}}, 0.4 * 0.75},
            {{.spacing = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {0, -1}}, quarter * 0.25},
            {{.angle = 0.3F, .spacing = 1, .marks = {.width = 0.4F}, .dashes = 4, .lengths = {2, -0.5F, 0, -0.5F}}, (0.4 * 2 / 3) + (quarter * 0.16 / 3)}}));
    const auto unit = GENERATE(0.2F, 0.05F, 0.01F);
    CAPTURE(share, unit);
    with_image(side, side, [family, share, unit](const Image& image) {
        const auto actual = image.pass("viewport_marked", {flat(image)}, {image.uniform(laid(image, unit)), image.uniform(lines(family))});
        CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(share, unit > 0.1F ? 0.04 : 0.015));
        CHECK(std::ranges::all_of(actual, [](const auto& texel) static { return texel[3] >= 0 && texel[3] <= 1; }));
    });
}

TEST_CASE("Each next row of dashes begins its shift later", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const hatch_family family{.spacing = 1, .shift = 1, .marks = {.width = 1}, .dashes = 2, .lengths = {1, -3}};
        const auto actual = image.pass("viewport_marked", {flat(image)}, {image.uniform(laid(image, 0.4F)), image.uniform(lines(family))});
        const Surface surface{.image = image};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float along = surface.x(x) / 0.4F;
            const float row = std::round(-surface.x(y) / 0.4F);
            const float place = along - row - (4 * std::floor((along - row) / 4));
            const float edge = std::min(std::abs(place - 1), std::min(place, 4 - place));
            const float border = std::abs(std::abs((-surface.x(y) / 0.4F) - row) - 0.5F);
            CAPTURE(x, y, place);
            CHECK((edge < 0.26F || border < 0.26F || std::abs(texel[3] - (place < 1 ? 1.0F : 0.0F)) < 1e-3F));
        });
    });
}

TEST_CASE("A pattern started again some lines and repeats away draws every stray, stroke and width where it was", "[gpu]") {
    const auto family = GENERATE(
        hatch_family{
            .angle = 0.3F,
            .spacing = 1,
            .shift = 0.4F,
            .wander = 0.3F,
            .wave = 3,
            .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .thinning = 0.4F, .unevenness = 0.4F, .pressure = {1, 1}}
        },
        hatch_family{.angle = 0.3F, .spacing = 1, .shift = 0.4F, .wander = 0.3F, .wave = 3, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {2, -0.7F}},
        hatch_family{.angle = 0.3F, .spacing = 1, .shift = 0.4F, .wander = 0.3F, .wave = 3, .marks = {.width = 0.6F, .thinning = 0.7F}});
    with_image(side, side, [family](const Image& image) {
        constexpr std::int32_t lines_away = 37;
        constexpr std::int32_t repeats_away = -11;
        const float repeat = family.dashes > 0U ? 2.7F : std::max(0.85F * family.marks.length, 1.0F);
        const float along = (static_cast<float>(repeats_away) * repeat) + (static_cast<float>(lines_away) * family.shift);
        const float across = static_cast<float>(lines_away);
        auto again = family;
        again.origin = {(along * std::cos(family.angle)) - (across * std::sin(family.angle)), (along * std::sin(family.angle)) + (across * std::cos(family.angle))};
        again.line = lines_away;
        again.repeat = repeats_away;
        const auto drawn = [&](const hatch_family& held) { return image.pass("viewport_marked", {flat(image)}, {image.uniform(laid(image, 0.4F)), image.uniform(lines(held))}); };
        const auto before = drawn(family);
        image.each_pixel(drawn(again), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(before[(y * side) + x][3], 2e-3));
        });
    });
}

TEST_CASE("A pattern that grew keeps its strays at a new start, on each of the three planes of a model", "[gpu]") {
    struct Facing {
        std::array<float, 3> across;
        std::array<float, 3> up;
        std::array<float, 3> right;
        std::array<float, 3> top;
    };

    const auto axis = GENERATE(0UZ, 1UZ, 2UZ);
    CAPTURE(axis);
    with_image(side, side, [axis](const Image& image) {
        constexpr std::array<Facing, 3> facings{{{{0, 0, 1}, {0, 1, 0}, {0, 1, 0}, {-1, 0, 0}}, {{1, 0, 0}, {0, 0, 1}, {1, 0, 0}, {0, -1, 0}}, {{1, 0, 0}, {0, 1, 0}, {1, 0, 0}, {0, 1, 0}}}};
        constexpr std::int32_t largest = 8;
        constexpr std::int32_t lines_away = 5 * largest;
        constexpr std::int32_t repeats_away = -3 * largest;
        const auto& [across, up, right, top] = facings[axis];
        const hatch_family family{
            .angle = 0.3F,
            .spacing = 1,
            .shift = 0.4F,
            .wander = 0.3F,
            .wave = 3,
            .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .thinning = 0.4F, .unevenness = 0.4F, .pressure = {1, 1}}
        };
        auto marks = laid(image, 0.1F);
        marks.paper = viewport_paper_model;
        marks.least = 5;
        marks.steps = 3;
        marks.frame.across = {.x = across[0], .y = across[1], .z = across[2]};
        marks.frame.up = {.x = up[0], .y = up[1], .z = up[2]};
        const auto drawn = [&](const viewport_mark& row) { return image.pass("viewport_marked", {flat(image)}, {image.uniform(marks), image.uniform(row)}); };
        const auto before = drawn(lines(family));

        const float along = (static_cast<float>(repeats_away) * 0.85F * family.marks.length) + (static_cast<float>(lines_away) * family.shift);
        const float beside = static_cast<float>(lines_away);
        const float first = marks.unit * ((along * std::cos(family.angle)) - (beside * std::sin(family.angle)));
        const float second = marks.unit * ((along * std::sin(family.angle)) + (beside * std::cos(family.angle)));
        marks.frame.origin = {.x = (first * right[0]) + (second * top[0]), .y = (first * right[1]) + (second * top[1]), .z = (first * right[2]) + (second * top[2])};
        auto again = lines(family);
        *std::array{&again.lines[0], &again.lines[1], &again.family.line}[axis] = lines_away;
        *std::array{&again.repeats[0], &again.repeats[1], &again.family.repeat}[axis] = repeats_away;
        image.each_pixel(drawn(again), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(before[(y * side) + x][3], 2e-3));
        });
    });
}

TEST_CASE("Staggered dashes even out where a slanted plane crowds two rows into each pixel", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        constexpr float slant = 16;
        const float rise = std::sqrt((slant * slant) - 1);
        const auto positions = Surface{.image = image}.positions([rise](float, float y) { return (rise * y) - 100; });
        auto marks = laid(image, 0.8F);
        marks.frame = {.origin = {.x = 0, .y = 0, .z = -100}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1 / slant, .z = rise / slant}};
        const hatch_family joints{.spacing = 1, .shift = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {1, -1}};
        image.each_pixel(image.pass("viewport_marked", {positions}, {image.uniform(marks), image.uniform(lines(joints))}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(0.25, 0.03));
        });
    });
}

TEST_CASE("A family marks its own material and cut alone, over the ones before it", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const hatch_family solid{.spacing = 1, .marks = {.width = 1}};
        const std::array rows{
            viewport_mark{.family = solid, .ink = {1, 0, 0, 1}, .material = 7, .cut = viewport_every_surface},
            viewport_mark{.family = solid, .ink = {0, 1, 0, 1}, .material = viewport_every_surface, .cut = 2}
        };
        auto marks = laid(image, 1);
        marks.count = 2;
        const auto packed = [](std::uint32_t material, std::uint32_t cut) static {
            const simd_uint2 held = viewport_identity_packed({.object = 1, .material = material, .cut = cut});
            return std::array{held.x, held.y};
        };
        const auto identities = std::views::indices(side * side)
                                | std::views::transform([&](NSUInteger at) { return packed(at % side < side / 2 ? 7U : 8U, at / side < side / 2 ? 2U : 0U); })
                                | std::ranges::to<std::vector>();
        const auto drawn = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRG32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{identities})));
        const auto actual = image.pass("viewport_marked", {flat(image), nil, nil, drawn}, {image.uniform(marks), checked(image.gpu.upload(rows))});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool cut = y < side / 2;
            const bool chosen = x < side / 2;
            CAPTURE(x, y);
            const auto expected = cut ? std::array{0.0F, 1.0F, 0.0F, 1.0F} : chosen ? std::array{1.0F, 0.0F, 0.0F, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 0.0F};
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("A hatch lies in the plane that opened each cut", "[gpu]") {
    constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
    with_image(side, side, [](const Image& image) static {
        const std::array cuts{
            viewport_plane{.origin = {.x = 0, .y = 0, .z = -10}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
            viewport_plane{.origin = {.x = 0.3F, .y = 0.1F, .z = -9.7F}, .across = {.x = diagonal, .y = 0, .z = diagonal}, .up = {.x = 0, .y = 1, .z = 0}}
        };
        const auto positions = Surface{.image = image}.positions([](float x, float) static { return x - 10; });
        const simd_uint2 held = viewport_identity_packed({.object = 1, .material = 1, .cut = 2});
        const std::vector packed(side * side, std::array{held.x, held.y});
        const auto identities = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRG32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{packed})));
        const auto row = image.uniform(lines({.angle = 1, .spacing = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {3, -1}}));
        auto marks = laid(image, 0.4F);
        marks.paper = viewport_paper_cut;
        const auto actual = image.pass("viewport_marked", {positions, nil, nil, identities}, {image.uniform(marks), row, checked(image.gpu.upload(cuts))});
        marks.paper = viewport_paper_plane;
        marks.frame = cuts[1];
        const auto stated = image.pass("viewport_marked", {positions}, {image.uniform(marks), row});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stated[(y * side) + x], test::Tolerance{.absolute = 1e-4}));
        });
        CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(0.5 * 0.75, 0.04));
    });
}

TEST_CASE("Ink follows the tone between its two ends, and a missing tone leaves the surface bare", "[gpu]") {
    const auto [tone, ink] = GENERATE(table<float, float>({{0.8F, 0}, {0.2F, 1}, {0.5F, 0.5F}, {std::numeric_limits<float>::quiet_NaN(), 0}}));
    CAPTURE(tone);
    with_image(side, side, [tone, ink](const Image& image) {
        auto marks = laid(image, 0.001F);
        marks.tone = {0.8F, 0.2F};
        const auto actual =
            image.pass("viewport_marked", {flat(image), image.solid({tone, 0, 0, 1})}, {image.uniform(marks), image.uniform(lines({.spacing = 1, .marks = {.width = 0.6F, .full = 1}}))});
        CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(0.6 * ink, 1e-3));
    });
}

TEST_CASE("Units double to hold their least size, and lines stay where they were", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const auto row = lines({.spacing = 1, .marks = {.width = 0.5F}});
        const auto drawn = [&](float unit, float least, float steps = std::numeric_limits<float>::infinity()) {
            auto marks = laid(image, unit);
            marks.least = least;
            marks.steps = steps;
            return image.pass("viewport_marked", {flat(image)}, {image.uniform(marks), image.uniform(row)});
        };
        const auto grown = drawn(0.1F, 8);
        const auto stated = drawn(0.8F, 0);
        const auto limited = drawn(0.1F, 8, 2);
        const auto halfway = drawn(0.4F, 0);
        image.each_pixel(grown, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stated[(y * side) + x], test::Tolerance{.absolute = 1e-3}));
            CHECK_THAT(limited[(y * side) + x], Catch::Matchers::RangeEquals(halfway[(y * side) + x], test::Tolerance{.absolute = 1e-3}));
        });
    });
}

TEST_CASE("A slope prints the same marks from its derived normal as from its stored normal, borders included", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        constexpr float across = 0.3F;
        constexpr float down = 0.6F;
        const auto positions = Surface{.image = image}.positions([](float x, float y) static { return (across * x) + (down * y) - 10; });
        auto marks = laid(image, 0.5F);
        marks.paper = viewport_paper_model;
        marks.sharpness = 4;
        const auto row = image.uniform(lines({.angle = 0.3F, .spacing = 1, .marks = {.width = 0.9F}, .dashes = 2, .lengths = {0, -1}}));
        const float length = std::hypot(across, down, 1.0F);
        const auto derived = image.pass("viewport_marked", {positions}, {image.uniform(marks), row});
        const auto stored = image.pass("viewport_marked", {positions, nil, image.solid({-across / length, -down / length, 1 / length, 0}, side, side)}, {image.uniform(marks), row});
        image.each_pixel(derived, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stored[(y * side) + x], test::Tolerance{.absolute = 1e-3}));
        });
    });
}

TEST_CASE("Marks on a plane end where a surface stands in front of it", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Surface surface{.image = image};
        const auto scene = surface.positions([](float x, float) static { return x < 0 ? -5.0F : -15.0F; });
        auto marks = laid(image, 1);
        marks.frame.origin = {.x = 0, .y = 0, .z = -10};
        const auto actual = image.pass("viewport_plane_marked", {scene}, {image.uniform(marks), image.uniform(lines({.spacing = 1, .marks = {.width = 1}}))});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(surface.x(x) < 0 ? 0 : 1, 1e-4));
        });
    });
}

}
