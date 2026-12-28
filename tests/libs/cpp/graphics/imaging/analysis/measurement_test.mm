#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/session/session.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/measurement.h"
}

namespace imaging {

namespace {

using Catch::Matchers::RangeEquals;
using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Light_weights even_light{.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}};
constexpr imaging_measures colors{.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light};
constexpr std::array inks{std::array{0.125F, 0.0625F, 0.25F, 1.0F}, std::array{0.5F, 0.125F, 0.0F, 1.0F}, std::array{0.25F, 0.875F, 0.375F, 1.0F}};

struct Sample {
    std::array<double, 6> value;
    double weight;
};

auto whole(std::uint32_t width, std::uint32_t height) -> Sample_region { return {.left = 0, .top = 0, .right = static_cast<std::int32_t>(width), .bottom = static_cast<std::int32_t>(height)}; }

auto asked(const Imaging_measured& pixels, imaging_measurement measurement) -> imaging_measurement {
    measurement.rows = &pixels;
    measurement.row_count = 1;
    return measurement;
}

auto texels_within(double tolerance) {
    return [tolerance](const auto& left, const auto& right) { return std::ranges::equal(left, right, test::Tolerance{tolerance}); };
}

auto mean_of(std::span<const Sample> samples, std::invocable<const Sample&> auto term) -> double {
    const auto total = [samples](const auto& part) { return std::ranges::fold_left(samples | std::views::transform(part), 0.0, std::plus{}); };
    return total([&](const Sample& sample) { return sample.weight * term(sample); }) / total([](const Sample& sample) static { return sample.weight; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [READINGS]

TEST_CASE("Statistics of a region weigh each pixel by its coverage and its selection, over all of it and between two ranks", "[gpu][analysis]") {
    constexpr std::uint32_t width = 211U;
    constexpr std::uint32_t height = 150U;
    constexpr Sample_region region{.left = 7, .top = 5, .right = 205, .bottom = 141};
    constexpr std::array shares{0.25F, 0.75F};
    const auto banded = GENERATE(false, true);
    CAPTURE(banded);
    const auto coverage = [](std::uint32_t x, std::uint32_t y) static { return x < 70U && y < 70U ? (x * y % 97U == 0U ? 0.25F : 0.0F) : (x + y) % 5U == 0U ? 0.5F : 1.0F; };
    const auto selected = [](std::uint32_t x) static { return x < 120U ? 1.0F : 0.25F; };
    const auto light = [](std::uint32_t x, std::uint32_t y) static { return 0.25F + static_cast<float>((x * 31U + y * 17U) % 64U) / 32.0F; };
    auto samples = std::views::indices(width * height) | std::views::filter([&](std::uint32_t at) {
        return at % width >= 7U && at % width < 205U && at / width >= 5U && at / width < 141U && coverage(at % width, at / width) > 0.0F;
    }) | std::views::transform([&](std::uint32_t at) {
        const auto x = at % width;
        const auto y = at / width;
        const auto level = double{light(x, y)};
        return Sample{.value = {level, 0.5 * level, 0.25 * level, 0.5625 * level, (x + 0.5) / width, (y + 0.5) / height}, .weight = double{coverage(x, y)} * double{selected(x)}};
    }) | std::ranges::to<std::vector>();
    auto levels = samples | std::views::transform([](const Sample& sample) static { return sample.value[0]; }) | std::ranges::to<std::vector>();
    std::ranges::sort(levels);
    const auto limit = [&](float share) { return levels[static_cast<std::size_t>(std::ceil(double{share} * static_cast<double>(levels.size()))) - 1U]; };
    std::erase_if(samples, [&](const Sample& sample) { return banded && (sample.value[0] < limit(shares[0]) || sample.value[0] > limit(shares[1])); });

    const Imaging_measured settings{
        .measures = colors,
        .alpha = metal_pixel_alpha_premultiplied,
        .light = even_light,
        .region = region,
        .band = banded ? measured_band_ranks : measured_band_none,
        .low_rank = 0,
        .high_rank = 1,
        .coverage = 1
    };
    const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_ranged, .lanes = 0};
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto alpha = coverage(x, y);
            const auto level = alpha * light(x, y);
            return std::array{level, 0.5F * level, 0.25F * level, alpha};
        });
        const auto selection = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{selected(x), 0.0F, 0.0F, 1.0F}; });
        const auto table = stage.picture(imaging_measurement_plan,
            asked(settings, {.ranks = &ranks}),
            imaging_measurement_role_readings,
            {{.role = imaging_measurement_role_picture, .object = picture}, {.role = imaging_measurement_role_selection, .object = selection}},
            {.width = measured_columns, .height = 1U});
        const auto statistics = [&](std::size_t lane) {
            const auto of_lane = [lane](const Sample& sample) { return sample.value[lane]; };
            const auto mean = mean_of(samples, of_lane);
            const auto variance = mean_of(samples, [&](const Sample& sample) { return std::pow(of_lane(sample) - mean, 2); });
            const auto [least, greatest] = std::ranges::minmax(samples | std::views::transform(of_lane));
            return std::array{mean, std::sqrt(variance), least, greatest};
        };
        const test::Tolerance close{.absolute = 1e-6, .relative = 2e-4};
        std::ranges::for_each(std::views::indices(4UZ), [&](std::size_t lane) {
            CAPTURE(lane);
            const std::array found{table[measured_column_mean][lane], table[measured_column_deviation][lane], table[measured_column_least][lane], table[measured_column_greatest][lane]};
            CHECK_THAT(found, RangeEquals(statistics(lane), close));
        });
        const auto across = statistics(4U);
        const auto down = statistics(5U);
        CHECK_THAT(table[measured_column_place], RangeEquals(std::array{across[0], down[0], across[1], down[1]}, close));
        const auto weight = std::ranges::fold_left(samples | std::views::transform(&Sample::weight), 0.0, std::plus{});
        const auto count = static_cast<double>(samples.size());
        CHECK_THAT(table[measured_column_amount], RangeEquals(std::array{weight, count, count / (198 * 136), 0.0}, close));
        const auto& peak = *std::ranges::max_element(samples, {}, [](const Sample& sample) static { return sample.value[0]; });
        CHECK_THAT(table[measured_column_peak], RangeEquals(std::array{peak.value[4], peak.value[5], peak.value[0], peak.weight}, close));
    }
}

TEST_CASE("Each reading and weight comes from straight light, and leaves out a pixel that lacks what it takes", "[gpu][analysis]") {
    struct Row {
        Imaging_measured settings;
        std::array<std::array<float, 4>, 5> expected;
    };

    constexpr std::array<std::array<float, 4>, 5> first{{{0.375F, 0.25F, 0.125F, 0.5F}, {0.125F, 0.125F, 0.125F, 1}, {1, 1, 1, 0}, {1, 1, 1, 1}, {0.25F, 0.25F, 0.25F, 1}}};
    constexpr std::array<std::array<float, 4>, 5> second{{{0.25F, 0.5F, 0.5F, 1}, {}, {1, 1, 1, 1}, {1, 0.75F, 1, 1}, {0.0625F, 0.125F, 0.0625F, 0.25F}}};
    auto [settings, expected] = GENERATE(values<Row>(
        {{.settings = {.reading = imaging_reading_turns}, .expected = {{{-1, 0, 0.25F, 1}, {0.70710678F, 0.70710678F, 0.125F, 1}, {}, {1, 0, 1, 1}, {0, 1, 0.25F, 1}}}},
            {.settings = {.reading = imaging_reading_difference}, .expected = {{{0.5F, 0.75F, 0.3125F, 1}, {}, {}, {0.25F, 0.25F, 0.0625F, 1}, {0.25F, 0.25F, 0.0625F, 1}}}},
            {.settings = {.reading = imaging_reading_errors}, .expected = {{{0.5F, 0, 0.25F, 1}, {}, {}, {0, 0.25F, 0, 1}, {0, 0.25F, 0, 1}}}},
            {.settings = {.reading = imaging_reading_clipping, .limits = {-std::numeric_limits<float>::infinity(), 0.5F}}, .expected = {{{1, 1, 0, 1}, {0, 0, 0, 1}, {}, {1, 1, 1, 1}, {0, 0, 0, 1}}}},
            {.settings = {.reading = imaging_reading_slope}, .expected = {{{-0.03515625F, 0, 0.03515625F, 1}, {}, {}, {}, {-0.140625F, 0, 0.140625F, 1}}}},
            {.settings = {.ranged = imaging_measure_hue}, .expected = {{{0.5F, 0.75F, 0.25F, 1}}}},
            {.settings = {.band = measured_band_limits, .low = 1, .high = 0.125F}, .expected = {{{}, {0.125F, 0.125F, 0.125F, 1}, {}, {1, 1, 1, 1}, {}}}},
            {.settings = {.band = measured_band_limits, .low = 0.125F, .high = 0.5F, .excess = 1}, .expected = {{{0.5F, 0.75F, 0.25F, 0.375F}, {}, {}, {}, {0.25F, 0.25F, 0.25F, 0.125F}}}},
            {.settings = {.gain = 4, .ranged_power = 2, .chroma_power = 1, .offset = -0.25F}, .expected = {{{0.5F, 0.75F, 0.25F, 0.25F}}}}}));
    CAPTURE(settings.reading, settings.ranged, settings.band, settings.gain);
    settings.measures = {.x = imaging_measure_light, .y = imaging_measure_peak, .z = imaging_measure_least, .w = imaging_measure_spread};
    settings.alpha = metal_pixel_alpha_premultiplied;
    settings.light = even_light;
    settings.region = whole(first.size(), 1U);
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

TEST_CASE("A reading starts at once, covers 63% of a change in its own time within its limits, and stands while nothing counts", "[gpu][analysis]") {
    struct Frame {
        std::array<float, 4> color;
        float elapsed;
        std::array<double, 3> held;
    };

    constexpr float rise = 0.5F;
    const double left = std::exp(-1.0);
    const std::array frames{
        Frame{.color = {2, 2, 8, 1}, .elapsed = rise, .held = {2, 2, 8}},
        Frame{.color = {4, 1, 50, 1}, .elapsed = rise, .held = {std::lerp(4.0, 2.0, left), std::lerp(1.5, 2.0, std::sqrt(left)), std::lerp(16.0, 8.0, left)}},
        Frame{.color = {}, .elapsed = rise, .held = {std::lerp(4.0, 2.0, left), std::lerp(1.5, 2.0, std::sqrt(left)), std::lerp(16.0, 8.0, left)}},
        Frame{.color = {3, 3, 3, 1}, .elapsed = 0, .held = {3, 3, 3}}
    };
    const Imaging_measured pixels{.measures = colors, .alpha = metal_pixel_alpha_straight, .light = even_light, .region = whole(4U, 4U)};
    @autoreleasepool {
        Operation_stage stage{4U, 4U};
        stage.stream.reset(graphics_stream_create());
        std::ranges::for_each(frames, [&](const Frame& frame) {
            CAPTURE(frame.color, frame.elapsed);
            const Imaging_followed followed{.elapsed = frame.elapsed, .rise = rise, .fall = 2 * rise, .least = 1.5F, .most = 16};
            const auto reading = stage.picture(imaging_measurement_plan,
                asked(pixels, {.single = 1U, .followed = &followed}),
                imaging_measurement_role_followed,
                {{.role = imaging_measurement_role_picture, .object = stage.plane([&](std::uint32_t, std::uint32_t) { return frame.color; })}},
                {.width = 1U, .height = 1U});
            CHECK_THAT(std::span{reading.front()}.first<3>(), RangeEquals(frame.held, test::Tolerance{.absolute = 0.0, .relative = 2e-6}));
        });
    }
}

// --- [RANKS]

TEST_CASE("Each share finds the exact pixel of its rank, among equals in the order of the picture, and none where no pixel counts", "[gpu][analysis]") {
    constexpr std::uint32_t width = 61U;
    constexpr std::uint32_t height = 37U;
    constexpr std::array shares{1.0F, 0.0F, 0.5F, 0.25F, 0.999F, 0.5F, 0.0625F};
    const auto levels = GENERATE(3U, 40009U);
    const auto lanes = GENERATE(0U, 1U);
    const auto uncovered = GENERATE(5U, 1U);
    CAPTURE(levels, lanes, uncovered);
    const auto pixel = [&](std::uint32_t x, std::uint32_t y) {
        const auto place = y * width + x;
        const auto value = (static_cast<float>(place * 7919U % levels) - static_cast<float>(levels / 2U)) * 0.37F;
        return std::array{value, static_cast<float>(place), 0.5F, place % uncovered == 0U ? 0.0F : 0.25F};
    };
    auto ranked = std::views::indices(width * height)
                  | std::views::transform([&](std::uint32_t at) { return pixel(at % width, at / width); })
                  | std::views::filter([](const std::array<float, 4>& held) static { return held[3] > 0.0F; })
                  | std::ranges::to<std::vector>();
    std::ranges::stable_sort(ranked, {}, [](const std::array<float, 4>& held) static { return held[0]; });
    const auto expected = shares | std::views::transform([&](float share) {
        const auto found = [&] {
            const auto& held = ranked[static_cast<std::size_t>(std::max(std::ceil(static_cast<double>(ranked.size()) * double{share}), 1.0)) - 1U];
            return std::array{held[0], held[lanes], held[2U * lanes], static_cast<float>(ranked.size())};
        };
        return ranked.empty() ? std::array<float, 4>{} : found();
    }) | std::ranges::to<std::vector>();
    const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_first, .lanes = lanes};
    const Imaging_measured unread{};
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto actual = stage.picture(imaging_measurement_plan,
            asked(unread, {.ranks = &ranks}),
            imaging_measurement_role_ranks,
            {{.role = imaging_measurement_role_quantities, .object = stage.plane(pixel)}},
            {.width = shares.size(), .height = 1U});
        CHECK_THAT(actual, RangeEquals(expected));
    }
}

TEST_CASE("Normal scores follow the rank a pixel holds in each lane of a reading, and their values lead back to it", "[gpu][analysis]") {
    constexpr std::uint32_t side = 64U;
    constexpr std::uint32_t steps = 1024U;
    const auto share_of = [](std::uint32_t at) static { return (static_cast<float>(at * 1103U % (side * side)) + 0.5F) / static_cast<float>(side * side); };
    const auto below = [](double score) static { return 0.5 * std::erfc(-score / std::numbers::sqrt2); };
    const Imaging_measured pixels{.measures = colors, .alpha = metal_pixel_alpha_opaque, .light = {.rgb = {.x = 1.0F, .y = 0.0F, .z = 0.0F}}, .region = whole(side, side)};
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{share_of(y * side + x), -share_of(y * side + x), 7.0F, 1.0F}; });
        const auto scores = stage.picture(imaging_measurement_plan, asked(pixels, {}), imaging_measurement_role_scores, {{.role = imaging_measurement_role_picture, .object = picture}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at);
            const auto [red, green, blue, light] = scores[at];
            CHECK_THAT((std::array{below(double{red}), 1.0 - below(double{green}), double{blue}, below(double{light})}),
                RangeEquals(std::array{double{share_of(at)}, double{share_of(at)}, 0.0, double{share_of(at)}}, test::Tolerance{2e-3}));
        });
        const auto values = stage.picture(
            imaging_measurement_plan, asked(pixels, {}), imaging_measurement_role_score_values, {{.role = imaging_measurement_role_picture, .object = picture}}, {.width = steps, .height = 1U});
        std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t at) {
            CAPTURE(at);
            CHECK_THAT(double{values[at][0]}, Catch::Matchers::WithinAbs(below(8.0 * at / (steps - 1.0) - 4.0), 2e-3));
        });
    }
}

// --- [PALETTES]

TEST_CASE("A palette holds each flat color with its share and place, and paints an entry no pixel took in the color most took", "[gpu][analysis]") {
    constexpr Picture_size size{.width = 10U, .height = 4U};
    const auto ink_at = [](std::uint32_t x) static { return x < 4U ? 0UZ : x < 7U ? 1UZ : 2UZ; };
    const imaging_palette palette{.count = 6U, .turns = 4U, .samples = 0U, .perceived = 1U, .gamut = rec709_gamut};
    const Imaging_measured unread{};
    const auto share = [](std::size_t ink, float part) static { return std::array{inks[ink][0], inks[ink][1], inks[ink][2], part}; };
    @autoreleasepool {
        const Operation_stage stage{size.width, size.height};
        const auto painted = stage.plane([&](std::uint32_t x, std::uint32_t y) { return y == 0U ? std::array{9.0F, 9.0F, 9.0F, 0.0F} : inks[ink_at(x)]; });
        const auto read = [&](imaging_measurement_role role, Picture_size extent) {
            return stage.picture(imaging_measurement_plan, asked(unread, {.palette = &palette}), role, {{.role = imaging_measurement_role_quantities, .object = painted}}, extent);
        };
        const std::array<std::array<float, 4>, 12> expected{
            {share(0U, 0.4F), share(0U, 0), share(1U, 0.3F), share(1U, 0), share(2U, 0.3F), share(2U, 0), {0.2F, 0.625F, 0, 12}, {}, {0.55F, 0.625F, 0, 9}, {}, {0.85F, 0.625F, 0, 9}, {}}
        };
        CHECK_THAT(read(imaging_measurement_role_palette, {.width = 6U, .height = 2U}), RangeEquals(expected, texels_within(4e-6)));
        CHECK_THAT(read(imaging_measurement_role_entries, {.width = 6U, .height = 1U}),
            RangeEquals(std::array{share(0U, 1), share(0U, 1), share(1U, 1), share(0U, 1), share(2U, 1), share(0U, 1)}, texels_within(4e-6)));
        const auto labels = read(imaging_measurement_role_labels, size);
        std::ranges::for_each(std::views::indices(labels.size()), [&](std::size_t at) {
            CAPTURE(at);
            CHECK(labels[at][0] == (at < size.width ? -1.0F : 2.0F * static_cast<float>(ink_at(static_cast<std::uint32_t>(at) % size.width))));
        });
    }
}

// --- [SCOPES]

TEST_CASE("A histogram counts a region by the share its selection keeps, and leaves a pixel out of the plane whose measure it lacks", "[gpu][analysis]") {
    constexpr std::uint32_t side = 96U;
    constexpr double repeats = 22.0 * 92.0;
    constexpr std::array counts{0.0, repeats, 0.0, repeats, 0.0, repeats, 2.0 * repeats, 0.0, 0.0, repeats, 0.0, repeats};
    const auto share = GENERATE(1.0F, 0.25F);
    CAPTURE(share);
    const Imaging_measured pixels{
        .measures = {.x = imaging_measure_hue, .y = imaging_measure_green}, .alpha = metal_pixel_alpha_straight, .light = even_light, .region = {.left = 2, .top = 1, .right = 90, .bottom = 93}
    };
    const imaging_scope_view view{
        .drawing = {
            .scope = {.kind = imaging_scope_kind_histogram, .columns = 6, .rows = 1, .planes = 2, .levels = {.stops = 0, .start = -1.0F / 12.0F, .bins = 6, .toe = 0}, .seed = 7, .pixels = pixels}
        }
    };
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static {
            constexpr std::array<std::array<float, 4>, 4> primaries{{{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}, {0.5F, 0.5F, 0.5F, 1}}};
            return primaries[x % primaries.size()];
        });
        const auto selection = stage.plane(Picture_size{.width = 1U, .height = 1U}, [&](std::uint32_t, std::uint32_t) { return std::array{share, 0.0F, 0.0F, 1.0F}; });
        const auto tallies = stage.items<std::uint32_t>(imaging_measurement_plan,
            asked(pixels, {.scope = &view}),
            imaging_measurement_role_tallies,
            counts.size(),
            {{.role = imaging_measurement_role_picture, .object = picture}, {.role = imaging_measurement_role_selection, .object = selection}});
        CHECK_THAT(tallies, RangeEquals(counts, [kept = double{share}](std::uint32_t found, double count) { return std::abs(found - kept * count) <= 5.0 * std::sqrt(count * kept * (1.0 - kept)); }));
    }
}

TEST_CASE("Every scope and the marks of its graticule show a color at its own level", "[gpu][analysis]") {
    struct Plot {
        imaging_scope scope;
        std::array<float, 4> color;
        imaging_scope_mark mark;
        std::array<double, 2> place;
    };

    constexpr std::uint32_t side = 120U;
    const packed_float4 white{1.0F, 1.0F, 1.0F, 1.0F};
    constexpr metal_packed_float4x4 vectorscope{.rows = {{0.5F, -0.115F, 0, 0}, {-0.454F, -0.386F, 0, 0}, {-0.046F, 0.501F, 0, 0}, {0.5F, 0.5F, 0, 1}}};
    const Imaging_measured pixels{.measures = {.x = imaging_measure_light}, .alpha = metal_pixel_alpha_straight, .light = even_light, .region = whole(side, side)};
    const auto scope = [&](imaging_scope_kind kind, std::uint32_t columns, std::uint32_t rows, imaging_scope_levels levels) {
        return imaging_scope{.kind = kind, .columns = columns, .rows = rows, .planes = 1, .levels = levels, .to_plane = vectorscope, .seed = 0, .pixels = pixels};
    };
    const auto plot = GENERATE_COPY(values<Plot>(
        {{.scope = scope(imaging_scope_kind_waveform, 40, 60, {.stops = 1, .start = 0.0625F, .bins = 10, .toe = 0}),
             .color = {1, 1, 1, 1},
             .mark = imaging_scope_level(1, 2, white),
             .place = {60, side * (1 - 4 * 10 / 60.0)}},
            {.scope = scope(imaging_scope_kind_histogram, 64, 1, {.stops = 1, .start = 1, .bins = 16, .toe = 1}),
                .color = {4, 4, 4, 1},
                .mark = imaging_scope_level(4, 2, white),
                .place = {side * ((1 + 2) * 16 / 64.0), 60}},
            {.scope = scope(imaging_scope_kind_plane, 60, 60, {.stops = 0, .start = 0, .bins = 60, .toe = 0}),
                .color = {0.75F, 0, 0, 1},
                .mark = {.from = imaging_scope_corner(0, 0.75F), .to = imaging_scope_corner(0, 0.75F), .from_place = {0, 0}, .to_place = {0, 0}, .width = 3, .ink = white},
                .place = {side * (0.5 + 0.5 * 0.75), side * (0.5 + 0.115 * 0.75)}}}));
    CAPTURE(plot.scope.kind);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([&](std::uint32_t, std::uint32_t) { return plot.color; });
        std::ranges::for_each(std::array{0UZ, 1UZ}, [&](std::size_t marks) {
            CAPTURE(marks);
            const imaging_scope_view view{
                .drawing = {.scope = plot.scope, .gain = marks == 0U ? 1000.0F : 0.0F, .fill = 1, .inks = {white}}, .marks = &plot.mark, .mark_count = marks, .width = side, .height = side
            };
            const auto drawn =
                stage.picture(imaging_measurement_plan, asked(plot.scope.pixels, {.scope = &view}), imaging_measurement_role_drawing, {{.role = imaging_measurement_role_picture, .object = picture}});
            const auto moments = Light_moments::of(drawn, side);
            CHECK_THAT(moments.across + 0.5, Catch::Matchers::WithinAbs(plot.place[0], 3));
            CHECK_THAT(moments.down + 0.5, Catch::Matchers::WithinAbs(plot.place[1], 3));
        });
    }
}

// --- [TILES]

TEST_CASE("Tones of uneven tiles are their exact ends or a rank to a 63rd of display code, and none where no pixel counts", "[gpu][analysis]") {
    constexpr Picture_size size{.width = 53U, .height = 119U};
    const auto [low, high] = GENERATE(table<float, float>({{0.0F, 1.0F}, {0.25F, 0.75F}}));
    CAPTURE(low, high);
    const auto level = [](std::uint32_t x, std::uint32_t y) static { return (static_cast<float>(x + 2U * y) - 8.0F) / 256.0F; };
    const auto covered = [](std::uint32_t x, std::uint32_t y) static { return x < 35U || y >= 59U; };
    const imaging_tiles tiles{.columns = 3U, .rows = 2U, .low = low, .high = high};
    const Imaging_measured pixels{.ranged = imaging_measure_light, .alpha = metal_pixel_alpha_straight, .light = even_light, .region = whole(size.width, size.height)};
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
                return std::clamp(level(at % size.width, at / size.width), 0.0F, 1.0F);
            }) | std::ranges::to<std::vector>();
            std::ranges::sort(levels);
            const auto ranked = [&](float share) {
                const auto held = double{levels[static_cast<std::size_t>(std::max(std::ceil(share * static_cast<float>(levels.size())), 1.0F)) - 1U]};
                return high - low >= 1.0F ? held : std::pow(std::round(63 * std::pow(held, 1 / 2.2)) / 63, 2.2);
            };
            const auto expected = levels.empty() ? std::array<double, 4>{} : std::array{ranked(low), ranked(high), 0.0, 1.0};
            CHECK_THAT(tones[tile], RangeEquals(expected, test::Tolerance{2e-6}));
        });
    }
}

}
