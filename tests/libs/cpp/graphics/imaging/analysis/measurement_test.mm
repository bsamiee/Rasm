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

}

// --- [TESTS] ---------------------------------------------------------------------------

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
    const auto measurement = [&](std::uint32_t single) {
        return imaging_measurement{.rows = &row, .row_count = 1, .shares = shares.data(), .share_count = shares.size(), .followed = nullptr, .single = single};
    };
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

}
