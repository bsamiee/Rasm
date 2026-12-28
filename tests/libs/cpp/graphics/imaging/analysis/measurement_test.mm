#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/measurement.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr Light_weights even_light{.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}};
constexpr imaging_measures colors{.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light};

struct Beside {
    id<MTLTexture> _Nullable other = nil;
    id<MTLTexture> _Nullable selection = nil;
    id<MTLTexture> _Nullable ranks = nil;
};

constexpr metal_packed_float4x4 vectorscope{.rows = {{0.5F, -0.115F, 0, 0}, {-0.454F, -0.386F, 0, 0}, {-0.046F, 0.501F, 0, 0}, {0.5F, 0.5F, 0, 1}}};

constexpr std::uint32_t palette_width = 10U;
constexpr std::uint32_t palette_height = 4U;
constexpr std::array inks{std::array{0.125F, 0.0625F, 0.25F, 1.0F}, std::array{0.5F, 0.125F, 0.0F, 1.0F}, std::array{0.25F, 0.875F, 0.375F, 1.0F}};

constexpr auto ink_at = [](std::uint32_t x) static { return x < 4U ? 0UZ : x < 7U ? 1UZ : 2UZ; };

constexpr Imaging_measured unread{};

auto whole(NSUInteger width, NSUInteger height) -> Sample_region { return {.left = 0, .top = 0, .right = static_cast<std::int32_t>(width), .bottom = static_cast<std::int32_t>(height)}; }

auto bound(id<MTLTexture> picture, Beside beside) -> std::vector<test::metal::Texture_binding> {
    std::vector<test::metal::Texture_binding> textures{{.index = 1, .texture = picture}};
    textures.append_range(std::array<test::metal::Texture_binding, 3>{{{.index = 2, .texture = beside.other}, {.index = 3, .texture = beside.selection}, {.index = 4, .texture = beside.ranks}}}
                          | std::views::filter([](const auto& binding) static { return binding.texture != nil; }));
    return textures;
}

auto readings(const Image& image, const Imaging_measured& settings, id<MTLTexture> picture, Beside beside = {}) -> std::vector<std::array<float, 4>> {
    const auto width = static_cast<std::uint32_t>(settings.region.right - settings.region.left);
    const auto height = static_cast<std::uint32_t>(settings.region.bottom - settings.region.top);
    const std::vector<std::byte> scratch(measured_scratch_bytes(width, height));
    return image.pass(
        {.entry = "imaging_measured",
            .buffers = {{.index = 0, .buffer = image.uniform(settings)}, {.index = 2, .buffer = checked(image.gpu.upload(scratch))}},
            .textures = bound(picture, beside),
            .threadgroup = MTLSizeMake(measured_group_side, measured_group_side, 1),
            .threadgroups = MTLSizeMake(measured_tiles(width), measured_tiles(height), 1)});
}

auto asked(const Imaging_measured& pixels, imaging_measurement measurement) -> imaging_measurement {
    measurement.rows = &pixels;
    measurement.row_count = 1;
    return measurement;
}

auto counted(imaging_measures measures) -> Imaging_measured { return {.measures = measures, .alpha = metal_pixel_alpha_straight, .light = even_light}; }

auto tally(const Image& image, const imaging_scope& scope, id<MTLTexture> picture, id<MTLBuffer> bins, id<MTLTexture> _Nullable selection = nil) -> Step {
    std::vector<test::metal::Texture_binding> textures{{.index = 0, .texture = picture}, {.index = 2, .texture = selection}};
    std::erase_if(textures, [](const auto& binding) static { return binding.texture == nil; });
    return test::metal::Dispatch{
        .entry = "imaging_scope_tally",
        .grid = MTLSizeMake(picture.width, picture.height, 1),
        .buffers = {{.index = 0, .buffer = image.uniform(scope)}, {.index = 2, .buffer = bins}},
        .textures = std::move(textures)
    };
}

auto emptied(const Image& image, const imaging_scope& scope) -> id<MTLBuffer> { return checked(image.gpu.upload(std::vector<std::byte>(imaging_scope_bytes(&scope)))); }

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [READINGS]

TEST_CASE("A reading joins uneven tiles by their weights into the moments, extremes and place of the whole region", "[gpu][analysis]") {
    constexpr std::size_t width = 211;
    constexpr std::size_t height = 150;
    constexpr Sample_region region{.left = 7, .top = 5, .right = 205, .bottom = 141};
    const auto selected = GENERATE(false, true);
    CAPTURE(selected);
    const auto coverage = [](std::size_t x, std::size_t y) static { return x < 70 && y < 70 ? (x * y % 97 == 0 ? 0.25F : 0.0F) : (x + y) % 5 == 0 ? 0.5F : 1.0F; };
    const auto light = [](std::size_t x, std::size_t y) static { return x == 150 && y == 90 ? 9.0F : 0.25F + (static_cast<float>((x * 31 + y * 17) % 64) / 32.0F); };
    const auto kept = [=](std::size_t x, std::size_t y) { return selected && x >= 120 ? 0.25F : 1.0F; };

    struct Sample {
        std::array<double, 4> value;
        double weight;
        double x;
        double y;
    };

    const auto samples = std::views::cartesian_product(std::views::iota(region.top, region.bottom), std::views::iota(region.left, region.right)) | std::views::transform([&](const auto& at) {
        const auto [row, column] = at;
        const auto x = static_cast<std::size_t>(column);
        const auto y = static_cast<std::size_t>(row);
        const auto l = double(light(x, y));
        return Sample{.value = {l, 0.5 * l, 0.25 * l, 0.5625 * l}, .weight = double(coverage(x, y)) * double(kept(x, y)), .x = (double(column) + 0.5) / width, .y = (double(row) + 0.5) / height};
    }) | std::views::filter([](const Sample& sample) static {
        return sample.weight > 0;
    }) | std::ranges::to<std::vector>();
    const auto total = [&](auto term) { return std::ranges::fold_left(samples | std::views::transform([&](const Sample& sample) { return sample.weight * term(sample); }), 0.0, std::plus{}); };
    const double weight = total([](const Sample&) static { return 1.0; });
    const auto mean = [&](auto term) { return total(term) / weight; };
    const auto deviation = [&](auto term) {
        const double middle = mean(term);
        return std::sqrt(mean([&](const Sample& sample) { return std::pow(term(sample) - middle, 2); }));
    };
    const auto lanes = [](auto measure) { return std::array{measure(0UZ), measure(1UZ), measure(2UZ), measure(3UZ)}; };
    const auto lane = [](std::size_t at) static { return [at](const Sample& sample) { return sample.value[at]; }; };
    const auto across = [](const Sample& sample) static { return sample.x; };
    const auto down = [](const Sample& sample) static { return sample.y; };

    with_image(measured_columns, 1, [&](const Image& image) {
        const auto picture = image.plane(width, height, [&](NSUInteger x, NSUInteger y) {
            const float alpha = coverage(x, y);
            const float l = alpha * light(x, y);
            return std::array{l, 0.5F * l, 0.25F * l, alpha};
        });
        const auto selection = image.plane(width, height, [&](NSUInteger x, NSUInteger y) { return std::array{kept(x, y), 0.0F, 0.0F, 1.0F}; });
        const Imaging_measured settings{.measures = colors, .alpha = metal_pixel_alpha_premultiplied, .light = even_light, .region = region, .center = {}, .coverage = 1};
        const auto table = readings(image, settings, picture, {.selection = selected ? selection : nil});
        const auto matches = [&](Measured_column column, const std::array<double, 4>& expected, double tolerance) {
            CAPTURE(column);
            CHECK_THAT(table[column], Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-6, .relative = tolerance}));
        };
        matches(measured_column_mean, lanes([&](std::size_t at) { return mean(lane(at)); }), 2e-5);
        matches(measured_column_deviation, lanes([&](std::size_t at) { return deviation(lane(at)); }), 2e-4);
        matches(measured_column_least, lanes([&](std::size_t at) { return std::ranges::min(samples | std::views::transform(lane(at))); }), 1e-6);
        matches(measured_column_greatest, lanes([&](std::size_t at) { return std::ranges::max(samples | std::views::transform(lane(at))); }), 1e-6);
        const auto pixels = double((region.right - region.left) * (region.bottom - region.top));
        matches(measured_column_amount, {weight, double(samples.size()), double(samples.size()) / pixels, 0.0}, 2e-5);
        matches(measured_column_place, {mean(across), mean(down), deviation(across), deviation(down)}, 2e-4);
        matches(measured_column_peak, {150.5 / width, 90.5 / height, 9.0, double(coverage(150, 90)) * double(kept(150, 90))}, 1e-6);
    });
}

TEST_CASE("A region without a pixel reads as zero, and following it keeps what was held", "[gpu][analysis]") {
    const auto held = std::array{2.0F, 4.0F, 8.0F, 1.0F};
    with_image(measured_columns, 1, [&](const Image& image) {
        const Imaging_measured settings{.measures = colors, .alpha = metal_pixel_alpha_straight, .light = even_light, .region = whole(70, 3), .center = {}};
        const auto table = readings(image, settings, image.solid({1, 1, 1, 0}, 70, 3));
        CHECK_THAT(table, Catch::Matchers::RangeEquals(std::vector(measured_columns, std::array<float, 4>{})));
        const Imaging_followed followed{.elapsed = 1, .rise = 1, .fall = 1, .least = 0, .most = 100};
        const auto kept = image.pass("imaging_followed", {image.plane(table, measured_columns), image.solid(held, measured_columns)}, {image.uniform(followed)});
        CHECK_THAT(kept, Catch::Matchers::RangeEquals(std::vector(measured_columns, held)));
    });
}

TEST_CASE("Readings rise and fall in their own times, inside their limits, and start at once after a cut", "[gpu][analysis]") {
    constexpr float seconds = 0.5F;
    const auto elapsed = GENERATE(0.0F, 0.25F, 2.0F);
    CAPTURE(elapsed);
    with_image(1, 1, [&](const Image& image) {
        const std::array seen{4.0F, 1.0F, 50.0F, 3.0F};
        const std::array before{2.0F, 2.0F, 8.0F, 5.0F};
        const Imaging_followed settings{.elapsed = elapsed, .rise = seconds, .fall = 2 * seconds, .least = 1.5F, .most = 16};
        const auto actual = image.pass("imaging_followed", {image.solid(seen), image.solid(before)}, {image.uniform(settings)}).front();
        const auto moved = [&](float from, float to, float time) { return elapsed == 0 ? to : std::lerp(to, from, std::exp(-elapsed / time)); };
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{moved(2, 4, seconds), moved(2, 1.5F, 2 * seconds), moved(8, 16, seconds), 3.0F}, test::Tolerance{2e-6}));
    });
}

TEST_CASE("The weight of a pixel follows its light, its chroma, a band between ranks and its place in the region", "[gpu][analysis]") {
    constexpr std::array picture{
        std::array{0.75F, 0.5F, 0.25F, 1.0F}, std::array{0.125F, 0.125F, 0.125F, 1.0F}, std::array{1.0F, 1.0F, 1.0F, 0.0F}, std::array{1.0F, 1.0F, 1.0F, 1.0F}, std::array{0.25F, 0.25F, 0.25F, 1.0F}
    };
    const auto weighed = [&](Imaging_measured settings, const std::array<float, 5>& expected) {
        settings.measures = {.x = imaging_measure_light, .y = imaging_measure_peak, .z = imaging_measure_least, .w = imaging_measure_spread};
        settings.alpha = metal_pixel_alpha_straight;
        settings.light = even_light;
        settings.region = whole(picture.size(), 1);
        with_image(picture.size(), 1, [&](const Image& image) {
            const auto ranks = image.plane(std::array{std::array{0.2F, 0.0F, 0.0F, 1.0F}, std::array{0.6F, 0.0F, 0.0F, 1.0F}}, 2);
            const auto actual =
                image.pass({.entry = "imaging_quantities", .buffers = {{.index = 0, .buffer = image.uniform(settings)}}, .textures = bound(image.plane(picture, picture.size()), {.ranks = ranks})});
            CHECK_THAT(actual | std::views::transform([](const auto& texel) static { return texel[3]; }), Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
        });
    };
    weighed({}, {1, 1, 0, 1, 1});
    weighed({.gain = 1, .ranged_power = 2, .chroma_power = 1, .offset = 0.125F}, {0.25F, 0.125F, 0, 0.125F, 0.125F});
    weighed({.gain = 2, .ranged_power = 1, .offset = -0.5F}, {0.5F, 0, 0, 1.5F, 0});
    weighed({.band = measured_band_limits, .low = 0.125F, .high = 0.5F, .excess = 1}, {0.375F, 0, 0, 0, 0.125F});
    weighed({.ranged = imaging_measure_spread, .band = measured_band_limits, .low = 0.25F, .high = 1}, {1, 0, 0, 0, 0});
    weighed({.band = measured_band_limits, .low = 1, .high = 0.125F}, {0, 1, 0, 1, 0});
    weighed({.band = measured_band_ranks, .low_rank = 0, .high_rank = 1}, {1, 0, 0, 0, 1});
    weighed({.center = {.left = 1, .top = 0, .right = 4, .bottom = 1}, .surround = 0.75F}, {0.25F, 1, 0, 1, 0.25F});
}

TEST_CASE("Differences, clipping and slope come from straight light and leave out what either picture does not cover", "[gpu][analysis]") {
    constexpr std::array<float, 4> none{};
    const auto measured =
        [&](Imaging_measured settings, const std::vector<std::array<float, 4>>& picture, const std::vector<std::array<float, 4>>& other, const std::vector<std::array<float, 4>>& expected) {
            settings.alpha = metal_pixel_alpha_premultiplied;
            settings.light = even_light;
            settings.region = whole(picture.size(), 1);
            with_image(picture.size(), 1, [&](const Image& image) {
                const auto actual = image.pass(
                    {.entry = "imaging_quantities",
                        .buffers = {{.index = 0, .buffer = image.uniform(settings)}},
                        .textures = bound(image.plane(picture, picture.size()), {.other = image.plane(other, other.size())})});
                CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, [](const auto& left, const auto& right) static { return std::ranges::equal(left, right, test::Tolerance{1e-6}); }));
            });
        };
    constexpr std::array gray{0.25F, 0.25F, 0.25F, 1.0F};
    measured({.reading = imaging_reading_difference}, {{0.25F, 0.125F, 0.0F, 0.5F}, gray, none}, {{0.25F, 0.5F, 0.5F, 1.0F}, none, gray}, {{0.5F, 1.0F, 0.375F, 1.0F}, none, none});
    measured({.reading = imaging_reading_errors}, {{0.25F, 0.125F, 0.0F, 0.5F}, gray, none}, {{0.25F, 0.5F, 0.5F, 1.0F}, none, gray}, {{0.25F, 0.25F, 0.5F, 1.0F}, none, none});
    measured({.reading = imaging_reading_clipping, .limits = {-std::numeric_limits<float>::infinity(), 0.5F}},
        {{0.25F, 0.125F, 0.0F, 0.5F}, {0.75F, 0.25F, 0.5F, 1.0F}, none},
        {none, none, none},
        {{1.0F, 0.0F, 0.0F, 1.0F}, {1.0F, 0.0F, 1.0F, 1.0F}, none});
    measured({.reading = imaging_reading_slope}, {gray, gray, {0.75F, 0.75F, 0.75F, 1.0F}, none}, {none, none, none, none}, {{0, 0, 0, 1}, {0.0625F, 0, 0.0625F, 1}, none, none});
}

TEST_CASE("Hues on either side of the seam have their mean on it, and a gray has no part in it", "[gpu][analysis]") {
    constexpr std::array picture{std::array{1.0F, 0.0F, 0.9F, 1.0F}, std::array{0.9F, 0.0F, 1.0F, 1.0F}, std::array{0.5F, 0.5F, 0.5F, 1.0F}};
    const Imaging_measured settings{
        .reading = imaging_reading_turns,
        .measures = {.x = imaging_measure_hue, .y = imaging_measure_hue, .z = imaging_measure_light, .w = imaging_measure_spread},
        .alpha = metal_pixel_alpha_straight,
        .light = even_light,
        .region = whole(picture.size(), 1),
        .center = {}
    };
    with_image(measured_columns, 1, [&](const Image& image) {
        const auto table = readings(image, settings, image.plane(picture, picture.size()));
        const auto& mean = table[measured_column_mean];
        CHECK_THAT(mean, Catch::Matchers::RangeEquals(std::array{std::cos(std::numbers::pi / 30), 0.0, 0.475, 1.0}, test::Tolerance{.absolute = 1e-5, .relative = 1e-5}));
        CHECK(table[measured_column_amount][1] == 2.0F);
    });
}

TEST_CASE("A band between two shares keeps the pixels from the one rank to the other", "[gpu][analysis]") {
    constexpr std::uint32_t width = 61U;
    constexpr std::uint32_t height = 37U;
    constexpr std::array shares{0.25F, 0.75F};
    const auto light = [](std::uint32_t x, std::uint32_t y) static { return static_cast<float>(((y * width + x) * 7919U % (width * height)) + 1U) / 1024.0F; };
    const Imaging_measured row{
        .measures = colors, .alpha = metal_pixel_alpha_straight, .light = even_light, .region = whole(width, height), .center = {}, .band = measured_band_ranks, .low_rank = 0, .high_rank = 1
    };
    const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_ranged, .lanes = 0};
    const auto measurement = [&](std::uint32_t single) { return asked(row, {.single = single, .ranks = &ranks}); };
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const float held = light(x, y);
            return std::array{held, held, held, 1.0F};
        });
        const auto read = [&](std::uint32_t single) {
            return stage.picture(imaging_measurement_plan,
                measurement(single),
                imaging_measurement_role_readings,
                {{.role = imaging_measurement_role_picture, .object = picture}},
                {.width = single != 0U ? 1U : std::uint32_t{measured_columns}, .height = 1U});
        };
        const auto table = read(0U);
        const auto rank = [](float share) static { return std::ceil(double{share} * width * height); };
        const auto level = [&](float share) { return rank(share) / 1024.0; };
        CHECK_THAT(table[measured_column_least][3], Catch::Matchers::WithinRel(level(shares[0]), 1e-6));
        CHECK_THAT(table[measured_column_greatest][3], Catch::Matchers::WithinRel(level(shares[1]), 1e-6));
        CHECK(double{table[measured_column_amount][1]} == rank(shares[1]) - rank(shares[0]) + 1);
        const auto& mean = table[measured_column_mean];
        CHECK(read(1U).front() == std::array{mean[0], mean[1], mean[2], table[measured_column_amount][0]});
    }
}

// --- [RANKS]

TEST_CASE("Each share finds the exact pixel of its rank, among equals in the order of the picture", "[gpu][analysis]") {
    constexpr std::uint32_t width = 61U;
    constexpr std::uint32_t height = 37U;
    constexpr std::array shares{1.0F, 0.0F, 0.5F, 0.25F, 0.999F, 0.5F, 0.0625F};
    const auto levels = GENERATE(3U, 40009U);
    const auto lanes = GENERATE(0U, 1U);
    CAPTURE(levels, lanes);
    const auto pixel = [levels](std::uint32_t x, std::uint32_t y) {
        const auto place = y * width + x;
        const auto value = (static_cast<float>(place * 7919U % levels) - static_cast<float>(levels / 2U)) * 0.37F;
        return std::array{value, static_cast<float>(place), 0.5F, place % 5U == 0U ? 0.0F : 0.25F};
    };
    auto ranked = std::views::indices(width * height)
                  | std::views::transform([&](std::uint32_t at) { return pixel(at % width, at / width); })
                  | std::views::filter([](const std::array<float, 4>& held) static { return held[3] > 0.0F; })
                  | std::ranges::to<std::vector>();
    std::ranges::stable_sort(ranked, {}, [](const std::array<float, 4>& held) static { return held[0]; });
    const auto expected = shares | std::views::transform([&](float share) {
        const auto count = static_cast<double>(ranked.size());
        const auto& found = ranked[static_cast<std::size_t>(std::max(std::ceil(count * double{share}), 1.0)) - 1U];
        return lanes != 0U ? std::array{found[0], found[1], found[2], static_cast<float>(ranked.size())} : std::array{found[0], found[0], found[0], static_cast<float>(ranked.size())};
    }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_first, .lanes = lanes};
        const auto actual = stage.picture(imaging_measurement_plan,
            asked(unread, {.ranks = &ranks}),
            imaging_measurement_role_ranks,
            {{.role = imaging_measurement_role_quantities, .object = stage.plane(pixel)}},
            {.width = shares.size(), .height = 1U});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("A picture in which no pixel counts has a table of zeros", "[gpu][analysis]") {
    constexpr std::array shares{0.0F, 1.0F};
    const auto lanes = GENERATE(0U, 1U);
    @autoreleasepool {
        const test::metal::Operation_stage stage{4U, 3U};
        const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_greatest, .lanes = lanes};
        const auto actual = stage.picture(imaging_measurement_plan,
            asked(unread, {.ranks = &ranks}),
            imaging_measurement_role_ranks,
            {{.role = imaging_measurement_role_quantities, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{2.0F, 3.0F, 4.0F, 0.0F}; })}},
            {.width = shares.size(), .height = 1U});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::vector<std::array<float, 4>>(shares.size())));
    }
}

TEST_CASE("Normal scores are the quantiles of the middle of each rank, shared by equals", "[gpu][analysis]") {
    constexpr std::array values{3.0F, 1.0F, 2.0F, 2.0F, 5.0F};
    constexpr std::array scores{0.5244005F, -1.2815516F, -0.2533471F, -0.2533471F, 1.2815516F};
    @autoreleasepool {
        const test::metal::Operation_stage stage{5U, 1U};
        const Imaging_measured pixels{.measures = colors, .alpha = metal_pixel_alpha_opaque, .light = even_light, .region = whole(5U, 1U)};
        const auto actual = stage.picture(imaging_measurement_plan,
            asked(pixels, {}),
            imaging_measurement_role_scores,
            {{.role = imaging_measurement_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{values[x], -values[x], 7.0F, 1.0F}; })}});
        std::ranges::for_each(std::views::zip(actual, scores), [](const auto& row) static {
            const auto& [texel, score] = row;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{score, -score, 0.0F, -score}, test::Tolerance{2e-6}));
        });
    }
}

// --- [PALETTES]

TEST_CASE("A palette holds each flat color with its share, the middle of its area and the pixels it took", "[gpu][analysis]") {
    const auto perceived = GENERATE(0U, 1U);
    CAPTURE(perceived);
    const imaging_palette palette{.count = 3U, .turns = 4U, .samples = 0U, .perceived = perceived, .gamut = rec709_gamut};
    const auto painted = [](std::uint32_t x, std::uint32_t y) static { return y == 0U ? std::array{9.0F, 9.0F, 9.0F, 0.0F} : inks[ink_at(x)]; };
    @autoreleasepool {
        const test::metal::Operation_stage stage{palette_width, palette_height};
        const test::metal::Supplied quantities{.role = imaging_measurement_role_quantities, .object = stage.plane(painted)};
        const auto found = stage.picture(imaging_measurement_plan, asked(unread, {.palette = &palette}), imaging_measurement_role_palette, {quantities}, {.width = 3U, .height = 2U});
        const std::vector expected{
            std::array{0.125F, 0.0625F, 0.25F, 0.4F},
            std::array{0.5F, 0.125F, 0.0F, 0.3F},
            std::array{0.25F, 0.875F, 0.375F, 0.3F},
            std::array{0.2F, 0.625F, 0.0F, 12.0F},
            std::array{0.55F, 0.625F, 0.0F, 9.0F},
            std::array{0.85F, 0.625F, 0.0F, 9.0F}
        };
        std::ranges::for_each(std::views::zip(found, expected), [](const auto& row) static {
            const auto& [texel, wanted] = row;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(wanted, test::Tolerance{4e-6}));
        });
        const auto labels = stage.picture(imaging_measurement_plan, asked(unread, {.palette = &palette}), imaging_measurement_role_labels, {quantities});
        std::ranges::for_each(std::views::indices(labels.size()), [&](std::size_t at) {
            const auto x = static_cast<std::uint32_t>(at) % palette_width;
            CAPTURE(at);
            CHECK(labels[at][0] == (at < palette_width ? -1.0F : static_cast<float>(ink_at(x))));
        });
    }
}

TEST_CASE("Entries no pixel took are painted in the color most pixels took", "[gpu][analysis]") {
    const auto samples = GENERATE(0U, 5U);
    CAPTURE(samples);
    @autoreleasepool {
        const test::metal::Operation_stage stage{palette_width, palette_height};
        const imaging_palette palette{.count = 6U, .turns = 2U, .samples = samples, .perceived = 0U, .gamut = rec709_gamut};
        const auto entries = stage.picture(imaging_measurement_plan,
            asked(unread, {.palette = &palette}),
            imaging_measurement_role_entries,
            {{.role = imaging_measurement_role_quantities, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return inks[1]; })}},
            {.width = 6U, .height = 1U});
        CHECK_THAT(entries, Catch::Matchers::RangeEquals(std::vector(6UZ, inks[1])));
    }
}

// --- [SCOPES]

TEST_CASE("Tallies keep odd whole numbers past what a float holds", "[gpu][analysis]") {
    constexpr std::uint32_t boundary = 1U << static_cast<unsigned>(std::numeric_limits<float>::digits);
    constexpr std::array source{std::array{1.0F, 2.0F, 4.0F, 0.5F}, std::array{4.0F, 1.0F, 2.0F, 0.75F}, std::array{1.0F, 4.0F, 1.0F, 0.0F}, std::array{2.0F, 1.0F, 2.0F, 1.0F}};
    constexpr std::array initial{boundary, 2U, 6U, 11U, boundary, 17U, 23U, 25U, boundary, 31U, boundary + 1U, 37U};
    constexpr std::array expected{boundary + 1U, 3U, 7U, 13U, boundary + 1U, 17U, 23U, 27U, boundary + 1U, 32U, boundary + 3U, 37U};
    const imaging_scope scope{
        .kind = imaging_scope_kind_histogram, .columns = 3, .rows = 1, .planes = 4, .levels = {.stops = 1, .start = 1, .bins = 1, .toe = 0}, .to_plane = {}, .seed = 0, .pixels = counted(colors)
    };
    with_image(source.size(), 1, [&](const Image& image) {
        const auto bins = checked(image.gpu.upload(initial));
        checked(image.gpu.run(std::array{tally(image, scope, image.plane(source, source.size()), bins)}));
        CHECK_THAT(test::metal::buffer_span<const std::uint32_t>(bins), Catch::Matchers::RangeEquals(expected));
    });
}

TEST_CASE("A soft selection counts its share of the pixels in whole numbers", "[gpu][analysis]") {
    constexpr NSUInteger side = 96;
    const auto share = GENERATE(0.0F, 0.25F, 1.0F);
    CAPTURE(share);
    const imaging_scope scope{
        .kind = imaging_scope_kind_waveform, .columns = side, .rows = 16, .planes = 1, .levels = {.stops = 0, .start = 0, .bins = 16, .toe = 0}, .to_plane = {}, .seed = 7, .pixels = counted(colors)
    };
    with_image(side, scope.rows, [&](const Image& image) {
        const auto bins = emptied(image, scope);
        const auto voted = tally(image, scope, image.solid({0.5F, 0.5F, 0.5F, 1.0F}, side, side), bins, image.solid({share, 0, 0, 1}));
        const auto tallies = image.pass({.entry = "imaging_scope_tallies", .buffers = {{.index = 0, .buffer = image.uniform(scope)}, {.index = 2, .buffer = bins}}}, {voted});
        const auto total = std::ranges::fold_left(tallies | std::views::transform([](const auto& texel) static { return double(texel[0]); }), 0.0, std::plus{});
        constexpr double pixels = side * side;
        CHECK_THAT(total, Catch::Matchers::WithinAbs(double(share) * pixels, share == 0.25F ? 5 * 41.6 : 0.0));
    });
}

TEST_CASE("A mark of the graticule lies where pixels of its color land on every scope", "[gpu][analysis]") {
    struct Plot {
        imaging_scope scope;
        std::array<float, 4> color;
        imaging_scope_mark mark;
    };

    constexpr std::array ink{1.0F, 1.0F, 1.0F, 1.0F};
    constexpr NSUInteger side = 120;
    const packed_float4 white{ink[0], ink[1], ink[2], ink[3]};
    const auto scope = [](imaging_scope_kind kind, std::uint32_t columns, std::uint32_t rows, imaging_scope_levels levels) {
        return imaging_scope{.kind = kind, .columns = columns, .rows = rows, .planes = 1, .levels = levels, .to_plane = vectorscope, .seed = 0, .pixels = counted({.x = imaging_measure_light})};
    };
    const auto plot = GENERATE_COPY(
        Plot{.scope = scope(imaging_scope_kind_waveform, 40, 60, {.stops = 0, .start = 0, .bins = 60, .toe = 0}), .color = {0.31F, 0.31F, 0.31F, 1}, .mark = imaging_scope_level(0.31F, 2, white)},
        Plot{.scope = scope(imaging_scope_kind_waveform, 40, 60, {.stops = 1, .start = 0.0625F, .bins = 10, .toe = 0}), .color = {1, 1, 1, 1}, .mark = imaging_scope_level(1, 2, white)},
        Plot{.scope = scope(imaging_scope_kind_histogram, 64, 1, {.stops = 1, .start = 1, .bins = 16, .toe = 1}), .color = {2, 2, 2, 1}, .mark = imaging_scope_level(2, 2, white)},
        Plot{
            .scope = scope(imaging_scope_kind_plane, 60, 60, {.stops = 0, .start = 0, .bins = 60, .toe = 0}),
            .color = {0.75F, 0, 0, 1},
            .mark = {.from = imaging_scope_corner(0, 0.75F), .to = imaging_scope_corner(0, 0.75F), .from_place = {0, 0}, .to_place = {0, 0}, .width = 3, .ink = white}
        });
    CAPTURE(plot.scope.kind, plot.scope.levels.stops);
    with_image(side, side, [&](const Image& image) {
        const auto middle = [&](float gain, std::uint32_t marks) {
            const auto bins = emptied(image, plot.scope);
            const imaging_scope_drawing drawn{.scope = plot.scope, .pixels = side * side, .gain = gain, .fill = 1, .width = 0, .apart = 0, .marks = marks, .inks = {white}, .ground = {}};
            const auto pixels =
                image.pass({.entry = "imaging_scope_drawn", .buffers = {{.index = 0, .buffer = image.uniform(drawn)}, {.index = 1, .buffer = image.uniform(plot.mark)}, {.index = 2, .buffer = bins}}},
                    {tally(image, plot.scope, image.solid(plot.color, side, side), bins)});
            std::array<double, 3> sums{};
            image.each_pixel(pixels, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
                sums[0] += double(pixel[3]);
                sums[1] += double(pixel[3]) * double(x);
                sums[2] += double(pixel[3]) * double(y);
            });
            REQUIRE(sums[0] > 0);
            return std::array{sums[1] / sums[0], sums[2] / sums[0]};
        };
        const auto traced = middle(1000, 0);
        const auto marked = middle(0, 1);
        const double bin = 1.5 * double(side) / double(std::max(plot.scope.kind == imaging_scope_kind_histogram ? plot.scope.columns : plot.scope.rows, 1U));
        CHECK_THAT(marked[0], Catch::Matchers::WithinAbs(traced[0], bin));
        CHECK_THAT(marked[1], Catch::Matchers::WithinAbs(traced[1], bin));
    });
}

TEST_CASE("A histogram counts any measure over a region alone, and leaves out a pixel that lacks it", "[gpu][analysis]") {
    constexpr std::uint32_t width = 12U;
    constexpr std::uint32_t height = 5U;
    auto pixels = counted({.x = imaging_measure_hue});
    pixels.region = {.left = 2, .top = 1, .right = 9, .bottom = 4};
    const imaging_scope_view view{
        .drawing =
            {.scope =
                    {.kind = imaging_scope_kind_histogram,
                        .columns = 6,
                        .rows = 1,
                        .planes = 1,
                        .levels = {.stops = 0, .start = -1.0F / 12.0F, .bins = 6, .toe = 0},
                        .to_plane = {},
                        .seed = 0,
                        .pixels = pixels}},
        .marks = nullptr,
        .mark_count = 0
    };
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static {
            constexpr std::array inks{std::array{1.0F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 1.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 1.0F, 1.0F}, std::array{0.5F, 0.5F, 0.5F, 1.0F}};
            return inks[x % inks.size()];
        });
        const auto tallies = stage.items<std::uint32_t>(
            imaging_measurement_plan, asked(pixels, {.scope = &view}), imaging_measurement_role_tallies, view.drawing.scope.columns, {{.role = imaging_measurement_role_picture, .object = picture}});
        CHECK_THAT(tallies, Catch::Matchers::RangeEquals(std::array{0U, 6U, 0U, 3U, 0U, 6U}));
    }
}

// --- [TILES]

TEST_CASE("Unequal tiles retain exact extremes or the nearest ranked display levels across a threadgroup stride", "[gpu][analysis]") {
    const auto [low, high] = GENERATE(table<float, float>({{0, 1}, {0.25F, 0.75F}, {0, 0.5F}}));
    CAPTURE(low, high);
    constexpr std::size_t width = 53;
    constexpr std::size_t columns = 3;
    constexpr std::size_t rows = 2;
    constexpr std::size_t height = rows * (imaging_tile_threads / (width / columns)) - 1;
    const auto tile = [](std::size_t pixel) static { return ((pixel % width + 1) * columns - 1) / width + columns * (((pixel / width + 1) * rows - 1) / height); };
    const auto level = [&](std::size_t pixel) { return (static_cast<float>(tile(pixel)) * 32.0F + static_cast<float>(pixel % 113) - 8.0F) / 192.0F; };
    const auto covered = [&](std::size_t pixel) { return tile(pixel) != 2 && pixel % 17 != 0; };
    std::array<std::vector<float>, columns * rows> tile_levels;
    std::ranges::for_each(std::views::indices(width * height) | std::views::filter(covered), [&](std::size_t pixel) { tile_levels[tile(pixel)].push_back(std::clamp(level(pixel), 0.0F, 1.0F)); });
    std::ranges::for_each(tile_levels, std::ranges::sort);
    const Imaging_measured pixels{.ranged = imaging_measure_light, .alpha = metal_pixel_alpha_premultiplied, .light = even_light, .region = whole(width, height)};
    const imaging_tiles tiles{.columns = columns, .rows = rows, .low = low, .high = high};
    with_image(columns, rows, [&](const Image& image) {
        const auto input = image.plane(width, height, [&](NSUInteger x, NSUInteger y) {
            const auto pixel = y * width + x;
            const float alpha = covered(pixel) ? 0.25F : 0.0F;
            return std::array{alpha * level(pixel) * 4, 0.0F, 0.0F, alpha};
        });
        const auto actual = image.pass(
            {.entry = "imaging_tile_tones",
                .buffers = {{.index = 0, .buffer = image.uniform(pixels)}, {.index = 1, .buffer = image.uniform(tiles)}},
                .textures = {{.index = 1, .texture = input}},
                .threadgroup = MTLSizeMake(imaging_tile_threads, 1, 1),
                .threadgroups = image.extent});
        image.each_pixel(actual, [&](NSUInteger column, NSUInteger row, const auto& tones) {
            CAPTURE(column, row);
            const auto& levels = tile_levels[row * columns + column];
            const auto ranked = [&](float share) {
                const auto rank = static_cast<std::size_t>(std::ceil(share * static_cast<float>(levels.size())));
                const auto y = static_cast<double>(levels[std::max(1UZ, rank) - 1]);
                return high - low >= 1 ? y : std::pow(std::round(63 * std::pow(y, 1 / 2.2)) / 63, 2.2);
            };
            const auto expected = levels.empty() ? std::array<double, 4>{} : std::array{ranked(low), ranked(high), 0.0, 1.0};
            CHECK_THAT(tones, Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
        });
    });
}

}
