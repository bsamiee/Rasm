#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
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
#include <random>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/reconstruction/history.h"
#include "graphics/reconstruction/motion.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 8U;
constexpr metal_accumulation unlimited{
    .interval = 1,
    .half_life = std::numeric_limits<float>::infinity(),
    .clip = std::numeric_limits<float>::infinity(),
    .certainty = std::numeric_limits<float>::infinity(),
    .separation = 0.1F,
    .turn = 0.5F,
    .exposure = 1
};

constexpr auto watchful = [] {
    auto settings = unlimited;
    settings.certainty = 3;
    return settings;
}();

constexpr std::array<float, 4> red{1, 0.1F, 0.1F, 1};
constexpr std::array<float, 4> gray{0.29134F, 0.29134F, 0.29134F, 1};

struct Frame {
    std::function<std::array<float, 4>(NSUInteger, NSUInteger)> color;
    std::function<float(NSUInteger)> depth{[](NSUInteger) static { return 2.0F; }};
    float exposure{1};
    std::function<std::array<float, 4>(NSUInteger, NSUInteger)> albedo{};

    static auto even(std::array<float, 4> color, float depth = 2) -> Frame {
        return {.color = [=](NSUInteger, NSUInteger) { return color; }, .depth = [=](NSUInteger) { return depth; }};
    }
};

struct Movement {
    std::array<float, 4> stored{0, 0, 1, 0};
    motion_field field{frame_motion_field};
    MTLPixelFormat depth{MTLPixelFormatR32Float};
};

struct History {
    std::array<id<MTLTexture>, 3> held;
    std::vector<Step> steps{};
};

auto blank(const Image& image, MTLPixelFormat format) -> id<MTLTexture> {
    return checked(image.gpu.texture(MTLSizeMake(side, side, 1), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
}

auto depth_picture(const Image& image, const Frame& frame, MTLPixelFormat format) -> id<MTLTexture> {
    const auto meters = std::views::indices(side * side) | std::views::transform([&](NSUInteger at) { return frame.depth(at % side); }) | std::ranges::to<std::vector<float>>();
    return checked(image.gpu.texture(MTLSizeMake(side, side, 1), format, MTLTextureUsageShaderRead, std::as_bytes(std::span{meters})));
}

auto with_albedo(const Image& image, const Frame& frame, NSUInteger slot, test::metal::Dispatch pass) -> test::metal::Dispatch {
    const auto drawn = frame.albedo ? std::vector{test::metal::Texture_binding{.index = slot, .texture = image.plane(side, side, frame.albedo)}} : std::vector<test::metal::Texture_binding>{};
    pass.textures.append_range(drawn);
    return pass;
}

auto gathered(const Image& image, metal_accumulation settings, const std::vector<Frame>& frames, const Movement& movement = {}) -> History {
    const auto motion = image.solid(movement.stored, side, side);
    const auto normal = image.solid({0, 0, 1, 0}, side, side);
    History history{.held = {image.solid({}, side, side), image.solid({}, side, side), blank(image, MTLPixelFormatRG32Uint)}};
    std::ranges::for_each(frames, [&](const Frame& frame) {
        const auto next = std::array{blank(image, MTLPixelFormatRGBA32Float), blank(image, MTLPixelFormatRGBA32Float), blank(image, MTLPixelFormatRG32Uint)};
        settings.exposure = frame.exposure;
        history.steps.push_back(with_albedo(image,
            frame,
            10U,
            test::metal::Dispatch{
                .entry = "history_accumulate",
                .grid = MTLSizeMake(side, side, 1),
                .buffers =
                    {{.index = 0,
                        .buffer = image.uniform(History_parameters{.accumulation = settings, .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}, .motion = movement.field})}},
                .textures = {
                    {.index = 0, .texture = next[0]},
                    {.index = 1, .texture = next[1]},
                    {.index = 2, .texture = next[2]},
                    {.index = 3, .texture = image.plane(side, side, frame.color)},
                    {.index = 4, .texture = motion},
                    {.index = 5, .texture = depth_picture(image, frame, movement.depth)},
                    {.index = 6, .texture = normal},
                    {.index = 7, .texture = history.held[0]},
                    {.index = 8, .texture = history.held[1]},
                    {.index = 9, .texture = history.held[2]}
                }
            }));
        history.held = next;
    });
    return history;
}

auto accumulated(const Image& image, metal_accumulation settings, const std::vector<Frame>& frames, const Movement& movement = {}) -> std::vector<std::array<float, 4>> {
    const auto history = gathered(image, settings, frames, movement);
    return image.read(history.held[0], history.steps);
}

auto filtered(const Image& image, metal_accumulation settings, float settled, const std::vector<Frame>& frames) -> std::vector<std::array<float, 4>> {
    auto [held, steps] = gathered(image, settings, frames);
    const auto smoothed = blank(image, MTLPixelFormatRGBA32Float);
    const auto shown = blank(image, MTLPixelFormatRGBA32Float);
    steps.emplace_back(test::metal::Dispatch{
        .entry = "history_filter",
        .grid = MTLSizeMake(side, side, 1),
        .buffers = {{.index = 0, .buffer = image.uniform(History_filter{.accumulation = settings, .settled = settled, .stride = 1})}},
        .textures = {{.index = 0, .texture = smoothed}, {.index = 2, .texture = held[0]}, {.index = 3, .texture = held[1]}, {.index = 4, .texture = held[2]}}
    });
    steps.push_back(
        with_albedo(image, frames.back(), 2U, {.entry = "history_compose", .grid = MTLSizeMake(side, side, 1), .textures = {{.index = 0, .texture = shown}, {.index = 1, .texture = smoothed}}}));
    return image.read(shown, steps);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Accumulation without a half life is the mean of every frame", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        const std::vector<Frame> frames{Frame::even({0, 1, 0.5F, 1}), Frame::even({1, 0, 0.5F, 1}), Frame::even({0.5F, 0.5F, 0, 1}), Frame::even({0.5F, 1, 1, 1})};
        image.each_pixel(accumulated(image, unlimited, frames), [](NSUInteger x, NSUInteger y, const auto& texel) static {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(0.5, 1e-4));
            CHECK_THAT(texel[1], Catch::Matchers::WithinAbs(0.625, 1e-4));
            CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(0.5, 1e-4));
        });
    });
}

TEST_CASE("A frame loses half its weight in one half life at any frame rate", "[gpu][reconstruction]") {
    const auto rate = GENERATE(4U, 16U, 60U);
    CAPTURE(rate);
    with_image(side, side, [rate](const Image& image) {
        auto settings = unlimited;
        settings.interval = 1.0F / static_cast<float>(rate);
        settings.half_life = 1;
        std::vector<Frame> frames(12UZ * rate, Frame::even({1, 1, 1, 1}));
        frames.insert(frames.end(), rate, Frame::even({0, 0, 0, 1}));
        const auto actual = accumulated(image, settings, frames);
        CHECK_THAT(actual.front()[0], Catch::Matchers::WithinAbs(0.5, 2e-3));
    });
}

TEST_CASE("A surface that comes into view starts from its own light, whether its depth is a picture or a depth buffer", "[gpu][reconstruction]") {
    const auto format = GENERATE(MTLPixelFormatR32Float, MTLPixelFormatDepth32Float);
    CAPTURE(format);
    with_image(side, side, [format](const Image& image) {
        std::vector<Frame> frames(20UZ, Frame::even({1, 1, 1, 1}, 0.25F));
        frames.push_back(Frame::even({0.25F, 0.5F, 0.75F, 1}, 0.5F));
        const auto actual = accumulated(image, unlimited, frames, {.depth = format});
        CHECK_THAT(actual.front()[0], Catch::Matchers::WithinAbs(0.25, 1e-5));
        CHECK_THAT(actual.front()[2], Catch::Matchers::WithinAbs(0.75, 1e-5));
    });
}

TEST_CASE("A steady point of light keeps its brightness in a bounded history", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        auto settings = unlimited;
        settings.clip = 1.25F;
        const Frame lit{.color = [](NSUInteger x, NSUInteger y) static { return x == 4U && y == 4U ? std::array<float, 4>{4, 4, 4, 1} : std::array<float, 4>{0.1F, 0.1F, 0.1F, 1}; }};
        const auto actual = accumulated(image, settings, std::vector(8UZ, lit));
        CHECK_THAT(actual[4U * side + 4U][0], Catch::Matchers::WithinAbs(4, 1e-4));
        CHECK_THAT(actual[4U * side + 5U][0], Catch::Matchers::WithinAbs(0.1, 1e-4));
    });
}

TEST_CASE("History follows a moving picture by the vectors to its last frame or by its velocity", "[gpu][reconstruction]") {
    constexpr float interval = 0.25F;
    const auto velocity = GENERATE(false, true);
    CAPTURE(velocity);
    with_image(side, side, [velocity](const Image& image) {
        auto settings = unlimited;
        settings.interval = interval;
        const auto shown = [](NSUInteger moved) static {
            return Frame{.color = [moved](NSUInteger x, NSUInteger) {
                const auto light = static_cast<float>((x + side - moved) % side);
                return std::array<float, 4>{light, light, light, 1};
            }};
        };
        auto field = frame_motion_field;
        field.span = velocity ? 1.0F : field.span;
        const auto actual = accumulated(image, settings, {shown(0), shown(1), shown(2)}, {.stored = {velocity ? 1.0F / interval : -1.0F, 0, 1, 0}, .field = field});
        CHECK_THAT(actual[4U * side + 6U][0], Catch::Matchers::WithinAbs(4, 1e-4));
    });
}

TEST_CASE("History follows a change of exposure", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        auto brighter = Frame::even({4, 4, 4, 1});
        brighter.exposure = 2;
        const auto actual = accumulated(image, unlimited, {Frame::even({0, 0, 0, 1}), Frame::even({2, 2, 2, 1}), Frame::even({0, 0, 0, 1}), Frame::even({2, 2, 2, 1}), brighter});
        CHECK_THAT(actual.front()[0], Catch::Matchers::WithinAbs(2.4, 1e-4));
    });
}

TEST_CASE("A lamp that changes color at one brightness starts its light anew", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        std::vector<Frame> frames(8UZ, Frame::even(red));
        frames.push_back(Frame::even(gray));
        CHECK_THAT(accumulated(image, watchful, frames).front()[0], Catch::Matchers::WithinAbs(gray[0], 1e-4));
    });
}

TEST_CASE("A dimmed lamp leaves no old light behind, though one sample a pixel hides the change", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        std::mt19937 random{7};
        const auto sampled = [&random](float light) {
            std::array<float, side * side> levels{};
            std::ranges::generate(levels, [&] { return std::bernoulli_distribution{}(random) ? 2.0F * light : 0.0F; });
            return Frame{.color = [levels](NSUInteger x, NSUInteger y) {
                const auto level = levels[y * side + x];
                return std::array{level, level, level, 1.0F};
            }};
        };
        auto settings = watchful;
        settings.response = 3;
        auto frames = std::views::repeat(1.0F, 60) | std::views::transform(sampled) | std::ranges::to<std::vector<Frame>>();
        frames.append_range(std::views::repeat(0.3F, 16) | std::views::transform(sampled) | std::ranges::to<std::vector<Frame>>());
        const auto shown = accumulated(image, settings, frames);
        const auto light = std::ranges::fold_left(shown, 0.0F, [](float sum, const auto& texel) static { return sum + texel[0]; }) / static_cast<float>(shown.size());
        CHECK_THAT(light, Catch::Matchers::WithinAbs(0.3, 0.15));
    });
}

TEST_CASE("A pixel with short history borrows light from its own surface alone, seen straight on or at a slant", "[gpu][reconstruction]") {
    constexpr float settled = 32;
    const auto count = GENERATE(1UZ, 40UZ);
    const auto slant = GENERATE(0.0F, 0.05F);
    CAPTURE(count, slant);
    with_image(side, side, [count, slant](const Image& image) {
        const auto checker = [](NSUInteger x, NSUInteger y) static { return (x + y) % 2U == 0U ? 0.5F : 1.5F; };
        const Frame noisy{
            .color =
                [&](NSUInteger x, NSUInteger y) {
                    const auto light = x < side / 2U ? checker(x, y) : 10.0F;
                    return std::array<float, 4>{light, light, light, 1};
                },
            .depth = [slant](NSUInteger x) { return (x < side / 2U ? 2.0F : 5.0F) / (1.0F - slant * static_cast<float>(x)); }
        };
        auto settings = unlimited;
        settings.separation = 0.01F;
        image.each_pixel(filtered(image, settings, settled, std::vector(count, noisy)), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            const bool inside = x > 0U && y > 0U && y + 1U < side;
            const auto expected = x >= side / 2U ? 10.0F : count > 1UZ ? checker(x, y) : 1.0F;
            CAPTURE(x, y);
            CHECK((!inside || std::abs(texel[0] - expected) < 1e-4F));
        });
    });
}

TEST_CASE("Two lamps of one brightness keep their colors on one wall", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        const Frame lit{.color = [](NSUInteger x, NSUInteger) static { return x < side / 2U ? red : gray; }};
        image.each_pixel(filtered(image, watchful, 32, std::vector(8UZ, lit)), [](NSUInteger x, NSUInteger y, const auto& texel) static {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(x < side / 2U ? red[0] : gray[0], 1e-4));
        });
    });
}

TEST_CASE("The pattern of a material stays as it was drawn while the light on it is cleaned", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        const auto pattern = [](NSUInteger x) static { return x % 2U == 0U ? 0.8F : 0.2F; };
        const Frame drawn{
            .color =
                [pattern](NSUInteger x, NSUInteger y) {
                    const auto light = pattern(x) * ((x + y) % 2U == 0U ? 0.5F : 1.5F);
                    return std::array{light, light, light, 1.0F};
                },
            .albedo = [pattern](NSUInteger x, NSUInteger) { return std::array{pattern(x), pattern(x), pattern(x), 1.0F}; }
        };
        image.each_pixel(filtered(image, unlimited, 32, {drawn}), [pattern](NSUInteger x, NSUInteger y, const auto& texel) {
            const bool inside = x > 0U && x + 1U < side && y > 0U && y + 1U < side;
            CAPTURE(x, y);
            CHECK((!inside || std::abs(texel[0] - pattern(x)) < 1e-4F));
        });
    });
}

TEST_CASE("Each round of a gathered view reads what the last one wrote, twice as far, and none reaches past the picture", "[reconstruction]") {
    using graphics::scheduling::listed;
    auto history = frame_history_live;
    history.rounds = 5;
    const scheduling_request request{.width = side, .height = side, .held = 1ULL << history_role_light | 1ULL << history_role_depth | 1ULL << history_role_motion};
    std::vector<std::max_align_t> storage(reconstruction_history_plan(&history, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(reconstruction_history_plan(&history, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    const auto passes = listed(plan.passes, plan.pass_count);
    const auto textures = [](const scheduling_pass& pass, std::uint32_t slot) static {
        return listed(pass.arguments, pass.argument_count)
               | std::views::filter([slot](const scheduling_argument& argument) { return argument.kind == scheduling_argument_kind_texture && argument.slot >= slot && argument.slot < slot + 2U; })
               | std::views::transform(&scheduling_argument::resource)
               | std::ranges::to<std::vector>();
    };
    const auto stride = [](const scheduling_pass& pass) static {
        const auto arguments = listed(pass.arguments, pass.argument_count);
        return static_cast<const History_filter*>(std::ranges::find(arguments, scheduling_argument_kind_record, &scheduling_argument::kind)->bytes)->stride;
    };
    REQUIRE(passes.size() == 4UZ);
    CHECK_THAT(passes | std::views::drop(1) | std::views::transform(stride), Catch::Matchers::RangeEquals(std::array{1U, 2U, 4U}));
    CHECK(std::ranges::all_of(passes | std::views::adjacent<2>, [&](const auto& pair) { return textures(std::get<1>(pair), 2U) == textures(std::get<0>(pair), 0U); }));
    CHECK(listed(plan.resources, plan.resource_count)[textures(passes.back(), 0U).front() - 1U].role == history_role_picture);
}

}
