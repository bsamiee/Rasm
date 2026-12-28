#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/blur.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Moments {
    double light;
    double across;
    double down;
    double wide;
    double high;
    double lean;
};

auto even(packed_float2 radius, float angle, Imaging_blur_edge edge) -> Imaging_blur {
    return {.radius = radius, .angle = angle, .opening = imaging_blur_opening_even, .softness = 0.42F, .pupil = {}, .highlights = 0.0F, .steadiness = 0.0F, .edge = edge};
}

auto along(packed_float2 travel, float phase) -> Imaging_path_blur {
    return {
        .travel = travel,
        .center = {0.5F, 0.5F},
        .zoom = 0.0F,
        .spin = 0.0F,
        .order = 1.0F,
        .roundness = 1.0F,
        .shutter = {.seconds = 0.0F, .opening = 0.0F, .closing = 0.0F, .phase = phase, .readout = {}},
        .dispersion = 0.0F,
        .edge = imaging_blur_edge_transparent
    };
}

auto blurred(const Image& image, const Imaging_blur& record, id<MTLTexture> picture, std::vector<test::metal::Texture_binding> beside = {}, std::uint32_t reads = imaging_blur_most_reads)
    -> std::vector<std::array<float, 4>> {
    beside.push_back({.index = 1, .texture = picture});
    return image.pass(
        {.entry = "imaging_blur",
            .buffers = {{.index = 0, .buffer = image.uniform(Imaging_blur_frame{.pixel = 1.0F, .reads = reads})}, {.index = 1, .buffer = image.uniform(record)}},
            .textures = std::move(beside)});
}

auto smeared(const Image& image, const Imaging_path_blur& record, id<MTLTexture> picture, std::uint32_t reads) -> std::vector<std::array<float, 4>> {
    return image.pass(
        {.entry = "imaging_path_blur",
            .buffers = {{.index = 0, .buffer = image.uniform(Imaging_blur_frame{.pixel = 1.0F, .reads = reads})}, {.index = 1, .buffer = image.uniform(record)}},
            .textures = {{.index = 1, .texture = picture}}});
}

auto leveled(const Image& image, const std::vector<std::array<float, 4>>& pixels, NSUInteger side) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:side height:side mipmapped:YES];
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const id<MTLTexture> texture = [image.gpu.device() newTextureWithDescriptor:descriptor];
    const auto level_view = [&](NSUInteger level) {
        return [texture newTextureViewWithPixelFormat:MTLPixelFormatRGBA32Float textureType:MTLTextureType2D levels:NSMakeRange(level, 1U) slices:NSMakeRange(0U, 1U)];
    };
    const auto settings = image.uniform(Imaging_downsample{.restraint = 0.0F});
    const auto first = image.plane(pixels, side);
    const auto steps = std::views::indices(texture.mipmapLevelCount) | std::views::transform([&](NSUInteger level) {
        return Step{test::metal::Dispatch{
            .entry = "imaging_downsample",
            .buffers = {{.index = 0, .buffer = settings}},
            .textures = {{.index = 0, .texture = level_view(level)}, {.index = 1, .texture = level == 0U ? first : level_view(level - 1U)}},
            .grid = MTLSizeMake(side >> level, side >> level, 1U)
        }};
    }) | std::ranges::to<std::vector>();
    checked(image.gpu.run(steps).transform([](const auto&) static {}));
    return texture;
}

auto moments(std::span<const std::array<float, 4>> pixels, std::size_t width) -> Moments {
    const auto total = [&](auto term) {
        return std::ranges::fold_left(
            std::views::indices(pixels.size()), 0.0, [&](double sum, std::size_t at) { return sum + double{pixels[at][0]} * term(static_cast<double>(at % width), static_cast<double>(at / width)); });
    };
    const auto light = total([](double, double) static { return 1.0; });
    const auto across = total([](double x, double) static { return x; }) / light;
    const auto down = total([](double, double y) static { return y; }) / light;
    return {
        .light = light,
        .across = across,
        .down = down,
        .wide = total([&](double x, double) { return (x - across) * (x - across); }) / light,
        .high = total([&](double, double y) { return (y - down) * (y - down); }) / light,
        .lean = total([&](double x, double y) { return (x - across) * (y - down); }) / light
    };
}

auto passes(const Imaging_blur& record, bool masked) -> std::vector<std::pair<std::string, bool>> {
    const Imaging_blur_frame frame{.pixel = 1.0F, .reads = imaging_blur_most_reads};
    const scheduling_request request{.width = 256U, .height = 128U, .held = (1ULL << imaging_blur_role_scene) | (masked ? 1ULL << imaging_blur_role_share : 0ULL)};
    std::vector<std::max_align_t> storage(imaging_blur_plan(&record, &frame, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_blur_plan(&record, &frame, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
    return graphics::scheduling::listed(plan.passes, plan.pass_count) | std::views::transform([](const scheduling_pass& pass) static {
        const auto shared = std::ranges::any_of(graphics::scheduling::listed(pass.arguments, pass.argument_count),
            [](const scheduling_argument& argument) static { return argument.kind == scheduling_argument_kind_texture && argument.slot == 2U && argument.resource != 0U; });
        return std::pair{std::string{pass.function}, shared};
    }) | std::ranges::to<std::vector>();
}

auto cut_normal_variance(double softness) -> double {
    constexpr int steps = 4096;
    const auto integral = [&](auto term) {
        return std::ranges::fold_left(std::views::indices(steps), 0.0, [&](double sum, int step) {
            const double place = (step + 0.5) / steps;
            return sum + term(place) * std::exp(-0.5 * place * place / (softness * softness));
        });
    };
    return integral([](double place) static { return place * place; }) / integral([](double) static { return 1.0; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An even blur spreads a point by its reach along and across the axis and leaves its middle in place", "[gpu][blur]") {
    constexpr NSUInteger side = 256;
    const auto [wide, narrow, angle] = GENERATE(table<float, float, float>({{24.0F, 24.0F, 0.0F}, {28.0F, 16.0F, 0.0F}, {28.0F, 16.0F, 0.5F}}));
    const auto column = GENERATE(as<NSUInteger>{}, 128, 131, 135);
    CAPTURE(wide, narrow, angle, column);
    with_image(side, side, [&](const Image& image) {
        std::vector<std::array<float, 4>> point(side * side);
        point[(side / 2U) * side + column] = {1.0F, 1.0F, 1.0F, 1.0F};
        const auto first = blurred(image, even({wide, 0.0F}, angle, imaging_blur_edge_transparent), image.plane(point, side));
        std::vector found{moments(blurred(image, even({narrow, 0.0F}, angle + std::numbers::pi_v<float> / 2.0F, imaging_blur_edge_transparent), image.plane(first, side)), side)};
        found.insert(found.end(), wide == narrow ? 1U : 0U, moments(blurred(image, even({wide, wide}, angle, imaging_blur_edge_transparent), leveled(image, point, side)), side));
        const double variance = cut_normal_variance(0.42);
        const double greater = variance * wide * wide;
        const double lesser = variance * narrow * narrow;
        const double cosine = std::cos(double{angle});
        const double sine = std::sin(double{angle});
        std::ranges::for_each(found, [&](const Moments& spread) {
            CHECK_THAT(spread.light, Catch::Matchers::WithinAbs(1.0, 0.01));
            CHECK_THAT(spread.across, Catch::Matchers::WithinAbs(static_cast<double>(column), 0.1));
            CHECK_THAT(spread.down, Catch::Matchers::WithinAbs(side / 2.0, 0.1));
            CHECK_THAT(spread.wide, Catch::Matchers::WithinRel(greater * cosine * cosine + lesser * sine * sine, 0.05));
            CHECK_THAT(spread.high, Catch::Matchers::WithinRel(greater * sine * sine + lesser * cosine * cosine, 0.05));
            CHECK_THAT(spread.lean, Catch::Matchers::WithinAbs((greater - lesser) * cosine * sine, 0.05 * greater));
        });
    });
}

TEST_CASE("A masked blur keeps both of its passes, each under the mask, and a round one reads the levels once", "[blur]") {
    CHECK(passes(even({24.0F, 8.0F}, 0.0F, imaging_blur_edge_clamp), true) == std::vector<std::pair<std::string, bool>>{{"imaging_blur", true}, {"imaging_blur", true}});
    CHECK(passes(even({24.0F, 24.0F}, 0.0F, imaging_blur_edge_clamp), true).back() == std::pair<std::string, bool>{"imaging_blur", true});
    CHECK(passes(even({24.0F, 24.0F}, 0.0F, imaging_blur_edge_clamp), false).back() == std::pair<std::string, bool>{"imaging_blur", false});
}

TEST_CASE("A blur along one direction leaves the rows beside a point dark", "[gpu][blur]") {
    constexpr NSUInteger side = 64;
    with_image(side, side, [](const Image& image) static {
        std::vector<std::array<float, 4>> point(side * side);
        point[(side / 2U) * side + side / 2U] = {1.0F, 1.0F, 1.0F, 1.0F};
        const auto found = blurred(image, even({12.0F, 0.0F}, 0.0F, imaging_blur_edge_transparent), image.plane(point, side));
        image.each_pixel(found, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            CHECK((y == side / 2U && x + 12U >= side / 2U && x <= side / 2U + 12U) == (texel[0] > 1e-6F));
        });
    });
}

TEST_CASE("A share of a blur blurs over that share of its reach", "[gpu][blur]") {
    constexpr NSUInteger side = 64;
    const auto across = GENERATE(0.0F, 24.0F);
    CAPTURE(across);
    with_image(side, side, [&](const Image& image) {
        const auto picture = image.plane(side, side, [](std::size_t x, std::size_t y) static { return std::array{static_cast<float>((x * 7U + y * 3U) % 13U), x < 30U ? 1.0F : 0.0F, 0.5F, 1.0F}; });
        const auto shared = blurred(image, even({24.0F, across}, 0.0F, imaging_blur_edge_clamp), picture, {{.index = 2, .texture = image.solid({0.5F, 0.0F, 0.0F, 0.0F})}});
        CHECK_THAT(shared, Catch::Matchers::RangeEquals(blurred(image, even({12.0F, 0.5F * across}, 0.0F, imaging_blur_edge_clamp), picture)));
        const auto none = blurred(image, even({24.0F, across}, 0.0F, imaging_blur_edge_clamp), picture, {{.index = 2, .texture = image.solid({0.0F, 0.0F, 0.0F, 0.0F})}});
        image.each_pixel(none, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{static_cast<float>((x * 7U + y * 3U) % 13U), x < 30U ? 1.0F : 0.0F, 0.5F, 1.0F}, test::Tolerance{1e-4}));
        });
    });
}

TEST_CASE("White stays white to its border where the edge is held or left out, and fades where nothing lies beyond", "[gpu][blur]") {
    constexpr NSUInteger side = 64;
    const auto [radius, softness] = GENERATE(table<packed_float2, float>({{{16.0F, 0.0F}, 0.42F}, {{16.0F, 16.0F}, 0.42F}, {{16.0F, 16.0F}, 16.0F}}));
    CAPTURE(radius.x, radius.y, softness);
    with_image(side, side, [&](const Image& image) {
        const auto white = leveled(image, std::vector<std::array<float, 4>>(side * side, {1.0F, 1.0F, 1.0F, 1.0F}), side);
        const auto edged = [&](Imaging_blur_edge edge) {
            auto record = even(radius, 0.0F, edge);
            record.softness = softness;
            return blurred(image, record, white);
        };
        std::ranges::for_each(std::array{edged(imaging_blur_edge_clamp), edged(imaging_blur_edge_normalize)}, [&](const std::vector<std::array<float, 4>>& kept) {
            CHECK_THAT(kept, Catch::Matchers::RangeEquals(std::vector<std::array<float, 4>>(side * side, {1.0F, 1.0F, 1.0F, 1.0F}), [](const auto& actual, const auto& expected) static {
                return std::ranges::equal(actual, expected, test::Tolerance{1e-4});
            }));
        });
        const auto faded = edged(imaging_blur_edge_transparent);
        CHECK(faded[(side / 2U) * side][3] < 0.65F);
        CHECK_THAT(faded[(side / 2U) * side + side / 2U][3], Catch::Matchers::WithinAbs(1.0F, 1e-3F));
    });
}

TEST_CASE("Steadiness keeps one hot pixel from lighting its neighbors and leaves an even picture as it was", "[gpu][blur]") {
    constexpr NSUInteger side = 32;
    const auto across = GENERATE(0.0F, 4.0F);
    CAPTURE(across);
    with_image(side, side, [&](const Image& image) {
        std::vector<std::array<float, 4>> lit(side * side, {3.0F, 3.0F, 3.0F, 1.0F});
        auto record = even({4.0F, across}, 0.0F, imaging_blur_edge_clamp);
        record.softness = 1.0F;
        record.steadiness = 1.0F;
        const auto beside = (side / 2U) * side + side / 2U + 1U;
        CHECK_THAT(blurred(image, record, image.plane(lit, side))[beside][0], Catch::Matchers::WithinRel(3.0F, 1e-3F));
        lit[beside - 1U] = {10'000.0F, 10'000.0F, 10'000.0F, 1.0F};
        CHECK(blurred(image, record, image.plane(lit, side))[beside][0] < 6.0F);
        record.steadiness = 0.0F;
        CHECK(blurred(image, record, image.plane(lit, side))[beside][0] > 100.0F);
    });
}

TEST_CASE("A picture that draws the opening gives each point its shape the right way round", "[gpu][blur]") {
    constexpr NSUInteger side = 128;
    constexpr NSUInteger opened = 32;
    with_image(side, side, [](const Image& image) static {
        const auto picture = image.plane(side, side, [](std::size_t x, std::size_t y) static {
            const float light = x >= 62U && x < 67U && y >= 62U && y < 67U ? 1.0F : 0.0F;
            return std::array{light, light, light, light};
        });
        const auto corner = image.plane(opened, opened, [](std::size_t x, std::size_t y) static { return std::array{0.0F, 0.0F, 0.0F, x < opened / 2U && y >= opened / 2U ? 1.0F : 0.0F}; });
        auto record = even({24.0F, 24.0F}, 0.0F, imaging_blur_edge_transparent);
        record.opening = imaging_blur_opening_picture;
        const auto found = moments(blurred(image, record, picture, {{.index = 3, .texture = corner}}), side);
        CHECK_THAT(found.across, Catch::Matchers::WithinAbs(64.0 - 12.0, 1.0));
        CHECK_THAT(found.down, Catch::Matchers::WithinAbs(64.0 + 12.0, 1.0));
        CHECK_THAT(found.wide, Catch::Matchers::WithinRel((24.0 * 24.0 / 12.0) + 2.0, 0.1));
    });
}

TEST_CASE("Twelve reads light the whole path of a thin line, none of it more than its share", "[gpu][blur]") {
    constexpr NSUInteger width = 128;
    constexpr NSUInteger height = 256;
    constexpr double reach = 36.0;
    with_image(width, height, [](const Image& image) static {
        const auto line = image.plane(width, height, [](std::size_t x, std::size_t) static { return x == 63U || x == 64U ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
        const auto found = smeared(image, along({static_cast<float>(reach), 0.0F}, 0.0F), line, 12U);
        std::ranges::for_each(std::views::iota(30UZ, 98UZ), [&](std::size_t column) {
            CAPTURE(column);
            const auto light = std::ranges::fold_left(std::views::indices(height), 0.0, [&](double sum, std::size_t row) { return sum + double{found[row * width + column][0]}; }) / double{height};
            CHECK_THAT(light, Catch::Matchers::WithinRel(1.0 / reach, 0.5));
        });
    });
}

TEST_CASE("An exposure that ends on the pictured moment leaves its trail behind the motion", "[gpu][blur]") {
    constexpr NSUInteger side = 128;
    with_image(side, side, [](const Image& image) static {
        std::vector<std::array<float, 4>> point(side * side);
        point[(side / 2U) * side + side / 2U] = {1.0F, 1.0F, 1.0F, 1.0F};
        const auto trailed = moments(smeared(image, along({20.0F, 0.0F}, -0.5F), image.plane(point, side), 40U), side);
        CHECK_THAT(trailed.light, Catch::Matchers::WithinAbs(1.0, 0.05));
        CHECK_THAT(trailed.across, Catch::Matchers::WithinAbs(side / 2.0 - 20.0, 1.0));
        const auto centered = moments(smeared(image, along({20.0F, 0.0F}, 0.0F), image.plane(point, side), 40U), side);
        CHECK_THAT(centered.across, Catch::Matchers::WithinAbs(side / 2.0, 1.0));
    });
}

}
