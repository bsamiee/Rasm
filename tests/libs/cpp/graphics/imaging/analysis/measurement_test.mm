#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/analysis/measurement.hxx"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using Catch::Matchers::RangeEquals;
using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr imaging_light_weights even_light{.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}};

auto asked(const imaging_measured& pixels, imaging_measurement measurement) -> imaging_measurement {
    measurement.rows = &pixels;
    measurement.row_count = 1;
    return measurement;
}

auto texels_within(double tolerance) {
    return [within = test::Tolerance{.absolute = tolerance}](const auto& left, const auto& right) { return std::ranges::equal(left, right, within); };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [READINGS]

TEST_CASE("Each reading and weight comes from straight light, and leaves out a pixel that lacks what it takes or holds endless light", "[gpu][analysis]") {
    struct Row {
        imaging_measured settings;
        std::array<std::array<float, 4>, 6> expected;
    };

    constexpr std::array<std::array<float, 4>, 6> first{
        {{0.375F, 0.25F, 0.125F, 0.5F}, {0.125F, 0.125F, 0.125F, 1}, {1, 1, 1, 0}, {0, std::numeric_limits<float>::infinity(), 0, 1}, {1, 1, 1, 1}, {0.25F, 0.25F, 0.25F, 1}}
    };
    constexpr std::array<std::array<float, 4>, 6> second{{{0.25F, 0.5F, 0.5F, 1}, {}, {1, 1, 1, 1}, {1, 1, 1, 1}, {1, 0.75F, 1, 1}, {0.0625F, 0.125F, 0.0625F, 0.25F}}};
    auto [settings, expected] = GENERATE(values<Row>(
        {{.settings = {.reading = imaging_reading_turns}, .expected = {{{-1, 0, 0.25F, 1}, {0.70710678F, 0.70710678F, 0.125F, 1}, {}, {}, {1, 0, 1, 1}, {0, 1, 0.25F, 1}}}},
            {.settings = {.reading = imaging_reading_difference}, .expected = {{{0.5F, 0.75F, 0.3125F, 1}, {}, {}, {}, {0.25F, 0.25F, 0.0625F, 1}, {0.25F, 0.25F, 0.0625F, 1}}}},
            {.settings = {.reading = imaging_reading_errors}, .expected = {{{0.5F, 0, 0.25F, 1}, {}, {}, {}, {0, 0.25F, 0, 1}, {0, 0.25F, 0, 1}}}},
            {.settings = {.reading = imaging_reading_clipping, .limits = {-std::numeric_limits<float>::infinity(), 0.5F}},
                .expected = {{{1, 1, 0, 1}, {0, 0, 0, 1}, {}, {}, {1, 1, 1, 1}, {0, 0, 0, 1}}}},
            {.settings = {.reading = imaging_reading_slope}, .expected = {{{-0.03515625F, 0, 0.03515625F, 1}, {}, {}, {}, {}, {-0.140625F, 0, 0.140625F, 1}}}},
            {.settings = {.ranged = imaging_measure_hue}, .expected = {{{0.5F, 0.75F, 0.25F, 1}}}},
            {.settings = {.band = imaging_measured_band_limits, .low = 1, .high = 0.125F}, .expected = {{{}, {0.125F, 0.125F, 0.125F, 1}, {}, {}, {1, 1, 1, 1}, {}}}},
            {.settings = {.band = imaging_measured_band_limits, .low = 0.125F, .high = 0.5F, .excess = 1}, .expected = {{{0.5F, 0.75F, 0.25F, 0.375F}, {}, {}, {}, {}, {0.25F, 0.25F, 0.25F, 0.125F}}}},
            {.settings = {.gain = 4, .ranged_power = 2, .chroma_power = 1, .offset = -0.25F}, .expected = {{{0.5F, 0.75F, 0.25F, 0.25F}}}}}));
    CAPTURE(settings.reading, settings.ranged, settings.band, settings.gain);
    settings.measures = {.x = imaging_measure_light, .y = imaging_measure_peak, .z = imaging_measure_least, .w = imaging_measure_spread};
    settings.alpha = shading_color_alpha_premultiplied;
    settings.light = even_light;
    @autoreleasepool {
        const Operation_stage stage{first.size(), 1U};
        const auto actual = stage.picture(imaging_measurement_plan,
            asked(settings, {}),
            imaging_measurement_role_quantities,
            {{.role = imaging_measurement_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return first[x]; })},
                {.role = imaging_measurement_role_other, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return second[x]; })}});
        CHECK_THAT(actual, RangeEquals(expected, texels_within(1e-6)));
    }
}

// --- [SCOPES]

TEST_CASE("Tallies keep odd whole numbers past what a float holds", "[gpu][analysis]") {
    constexpr std::uint32_t boundary = 1U << static_cast<unsigned>(std::numeric_limits<float>::digits);
    constexpr std::array source{std::array{1.0F, 2.0F, 4.0F, 0.5F}, std::array{4.0F, 1.0F, 2.0F, 0.75F}, std::array{1.0F, 4.0F, 1.0F, 0.0F}, std::array{2.0F, 1.0F, 2.0F, 1.0F}};
    constexpr std::array initial{boundary, 2U, 6U, 11U, boundary, 17U, 23U, 25U, boundary, 31U, boundary + 1U, 37U};
    constexpr std::array expected{boundary + 1U, 3U, 7U, 13U, boundary + 1U, 17U, 23U, 27U, boundary + 1U, 32U, boundary + 3U, 37U};
    constexpr imaging_scope scope{
        .kind = imaging_scope_kind_histogram,
        .columns = 3,
        .rows = 1,
        .planes = 4,
        .levels = {.stops = 1, .start = 1, .bins = 1, .toe = 0},
        .pixels = {
            .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
            .alpha = shading_color_alpha_straight,
            .light = even_light,
            .region = {.left = 0, .top = 0, .right = source.size(), .bottom = 1}
        }
    };
    with_image(source.size(), 1, [&](const Image& image) {
        const auto bins = checked(image.gpu.upload(initial));
        checked(image.gpu.run(std::array<Step, 1>{test::metal::Dispatch{
            .entry = "imaging_scope_tally",
            .grid = MTLSizeMake(source.size(), 1, 1),
            .buffers =
                {{.index = 0, .buffer = image.uniform(Placed_scope{.scope = scope, .place = {.whole = {.x = source.size(), .y = 1U}, .pixels = source.size()}})},
                    {.index = 1, .buffer = image.uniform(Scope_batch{.count = 1U, .bins = initial.size()})},
                    {.index = 2, .buffer = bins}},
            .textures = {{.index = 0, .texture = image.plane(source, source.size())}, {.index = 3, .texture = nil}}
        }}));
        CHECK_THAT(test::metal::buffer_span<const std::uint32_t>(bins), Catch::Matchers::RangeEquals(expected));
    });
}

// --- [TILES]

TEST_CASE("Tones of uneven tiles are their exact ends or a rank to a 63rd of display code, and none where no pixel counts", "[gpu][analysis]") {
    constexpr Picture_size size{.width = 53U, .height = 119U};
    const auto [low, high] = GENERATE(table<float, float>({{0.0F, 1.0F}, {0.25F, 0.75F}}));
    CAPTURE(low, high);
    const auto level = [](std::uint32_t x, std::uint32_t y) static { return (static_cast<float>(x + 2U * y) - 8.0F) / 256.0F; };
    const auto covered = [](std::uint32_t x, std::uint32_t y) static { return x < 35U || y >= 59U; };
    const imaging_tiles tiles{.columns = 3U, .rows = 2U, .low = low, .high = high};
    const imaging_measured pixels{.ranged = imaging_measure_light, .alpha = shading_color_alpha_straight, .light = even_light};
    @autoreleasepool {
        const Operation_stage stage{size.width, size.height};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{level(x, y), level(x, y), level(x, y), covered(x, y) ? 1.0F : 0.0F}; });
        const auto tones = stage.picture(imaging_measurement_plan,
            asked(pixels, {.tiles = &tiles}),
            imaging_measurement_role_tones,
            {{.role = imaging_measurement_role_picture, .object = picture}},
            {.width = tiles.columns, .height = tiles.rows});
        std::ranges::for_each(std::views::indices(tiles.columns * tiles.rows), [&](std::uint32_t tile) {
            CAPTURE(tile);
            const auto within = [](std::uint32_t at, std::uint32_t place, std::uint32_t count, std::uint32_t side) static { return at >= place * side / count && at < (place + 1U) * side / count; };
            auto levels = std::views::indices(size.width * size.height) | std::views::filter([&](std::uint32_t at) {
                const auto x = at % size.width;
                const auto y = at / size.width;
                return covered(x, y) && within(x, tile % tiles.columns, tiles.columns, size.width) && within(y, tile / tiles.columns, tiles.rows, size.height);
            }) | std::views::transform([&](std::uint32_t at) {
                return std::max(level(at % size.width, at / size.width), 0.0F);
            }) | std::ranges::to<std::vector>();
            std::ranges::sort(levels);
            const auto ranked = [&](float share) {
                const auto held = double{levels[static_cast<std::size_t>(std::max(std::ceil(share * static_cast<float>(levels.size())), 1.0F)) - 1U]};
                return high - low >= 1.0F ? held : std::pow(std::round(63 * std::pow(held, 1 / 2.2)) / 63, 2.2);
            };
            const auto expected = levels.empty() ? std::array<double, 4>{} : std::array{ranked(low), ranked(high), 0.0, 1.0};
            CHECK_THAT(tones[tile], RangeEquals(expected, test::Tolerance{.absolute = 2e-6}));
        });
    }
}

}
