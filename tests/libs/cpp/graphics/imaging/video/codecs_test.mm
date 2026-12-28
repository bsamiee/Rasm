#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/imaging/masks/chains.hpp"
#include "graphics/imaging/video/codecs.h"
#include "graphics/scheduling/plan.h"
#include "graphics/session/session.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/lowering.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 32U;

auto coded(std::uint32_t first, std::uint32_t second, std::uint32_t third) -> std::array<float, 4> {
    return {static_cast<float>(first) / 255, static_cast<float>(second) / 255, static_cast<float>(third) / 255, 1};
}

// --- [STREAMS]

auto portrait(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return coded(40 + 4 * x + 2 * y, 200 - 3 * x, 90 + 2 * y); }

auto lossless() -> imaging_codec {
    auto stream = imaging_codec_stream_clean;
    stream.partition = {.largest = 16U, .smallest = 8U, .spread = 0.5F, .precision = 1, .form = 0};
    stream.correction = {.quality = 100, .color = jpeg_color_code_ratio444, .steps = {}};
    stream.tolerance = 8;
    stream.smoothing = 0;
    stream.interval = 1;
    stream.frame = 1U;
    return {.stream = stream, .fields = nullptr};
}

auto decoder() -> Operation_stage {
    Operation_stage stage{side, side};
    stage.stream.reset(graphics_stream_create());
    return stage;
}

auto play(const Operation_stage& stage, const imaging_codec& clip, std::initializer_list<Supplied> given) -> void { stage.run(imaging_codec_plan, clip, std::span<const Supplied>{}, given); }

auto played(const Operation_stage& stage, const imaging_codec& clip, std::initializer_list<Supplied> given) -> std::vector<std::array<float, 4>> {
    MTLTextureDescriptor* const kept = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:side height:side mipmapped:NO];
    kept.storageMode = MTLStorageModeShared;
    const id<MTLTexture> shown = [stage.device newTextureWithDescriptor:kept];
    stage.run(imaging_codec_plan, clip, {.role = imaging_codec_role_shown, .object = shown}, given);
    std::vector<std::array<_Float16, 4>> texels(std::size_t{side} * side);
    [shown getBytes:texels.data() bytesPerRow:side * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U];
    return texels | std::views::transform([](const std::array<_Float16, 4>& texel) static {
        return std::array{static_cast<float>(texel[0]), static_cast<float>(texel[1]), static_cast<float>(texel[2]), static_cast<float>(texel[3])};
    }) | std::ranges::to<std::vector>();
}

auto check_each(std::span<const std::array<float, 4>> pixels, auto expected) -> void {
    std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
        const auto x = at % side;
        const auto y = at / side;
        CAPTURE(x, y);
        CHECK_THAT(pixels[at], Catch::Matchers::RangeEquals(std::array<float, 4>{expected(x, y)}, test::Tolerance{3.01 / 255}));
    });
}

// --- [JPEG]

auto gray(double code) -> std::array<float, 4> {
    const auto light = static_cast<float>(code / 255);
    return {light, light, light, 1.0F};
}

auto saved(const Operation_stage& stage, std::span<const imaging_jpeg_copy> copies, auto light) {
    return stage.picture(imaging_jpeg_plan,
        imaging_jpeg_history{.copies = copies.data(), .copy_count = copies.size()},
        imaging_jpeg_role_saved,
        {{imaging_jpeg_role_picture, stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(light(x, y)); })}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STREAMS]

TEST_CASE("A held picture is dragged by the motion of another clip though every correction arrives, by its own once they are lost, and recovers at its rate", "[gpu][media]") {
    const auto [role, lost, pace, recovery, pictures, travel] = GENERATE(table<imaging_codec_role, float, float, float, int, std::uint32_t>(
        {{imaging_codec_role_drag, 0.0F, 1.0F, 0.0F, 1, 4U},
            {imaging_codec_role_drag, 0.0F, 0.5F, 0.0F, 1, 2U},
            {imaging_codec_role_drag, 0.0F, 0.05F, 0.0F, 5, 1U},
            {imaging_codec_role_drag, 0.0F, 1.0F, std::numbers::ln2_v<float>, 1, 4U},
            {imaging_codec_role_motion, 1.0F, 1.0F, 0.0F, 1, 4U}}));
    CAPTURE(role, pace, recovery, pictures);
    @autoreleasepool {
        const auto stage = decoder();
        const auto still = stage.plane(portrait);
        const auto dance = stage.plane({.width = side / 2U, .height = side / 2U}, [](std::uint32_t, std::uint32_t) static { return std::array{2.0F, 0.0F, 1.0F, 0.0F}; });
        auto clip = lossless();
        clip.stream.motion.pace = pace;
        clip.stream.drag.pace = pace;
        clip.stream.damage.corrections = {lost, lost};
        clip.stream.damage.recovery = recovery;
        play(stage, clip, {{imaging_codec_role_picture, still}});
        std::ranges::for_each(std::views::indices(pictures - 1), [&](int) { play(stage, clip, {{imaging_codec_role_picture, still}, {role, dance}}); });
        check_each(played(stage, clip, {{imaging_codec_role_picture, still}, {role, dance}}), [&](std::uint32_t x, std::uint32_t y) {
            auto between = portrait(std::min(x + travel, side - 1U), y);
            std::ranges::transform(between, portrait(x, y), between.begin(), [&](float torn, float clean) { return std::lerp(clean, torn, std::exp(-recovery)); });
            return between;
        });
    }
}

TEST_CASE("A cut of the other clip keeps its movement going, and a cut of the picture shows the next shot where that is not lost", "[gpu][media]") {
    const auto lost = GENERATE(0.0F, 1.0F);
    CAPTURE(lost);
    @autoreleasepool {
        const auto stage = decoder();
        const auto still = stage.plane(portrait);
        const auto next_shot = [](std::uint32_t x, std::uint32_t y) static { return coded(220 - 3 * x - 4 * y, 30 + 5 * x, 60 + x + 3 * y); };
        const auto moving = [&](float across, float confidence) { return stage.plane([=](std::uint32_t, std::uint32_t) { return std::array{across, 0.0F, confidence, 0.0F}; }); };
        const auto past = moving(0, -1);
        auto clip = lossless();
        clip.stream.damage.pictures = {lost, lost};
        play(stage, clip, {{imaging_codec_role_picture, still}});
        play(stage, clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, moving(4, 1)}});
        check_each(played(stage, clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, past}}),
            [](std::uint32_t x, std::uint32_t y) static { return portrait(std::min(x + 8U, side - 1U), y); });
        clip.stream.frame = 0U;
        check_each(played(stage, clip, {{imaging_codec_role_picture, stage.plane(next_shot)}, {imaging_codec_role_drag, past}}),
            [&](std::uint32_t x, std::uint32_t y) { return lost > 0 ? portrait(std::min(x + 12U, side - 1U), y) : next_shot(x, y); });
    }
}

TEST_CASE("Blocks lose their corrections where the other clip moves, and heal under a stroke or where the picture changes past their detail", "[gpu][media]") {
    constexpr std::uint32_t stroked = 0U;
    constexpr std::uint32_t still = 1U;
    constexpr std::uint32_t dragged = 2U;
    constexpr std::uint32_t replaced = 3U;
    @autoreleasepool {
        const auto stage = decoder();
        const auto quarter = [](std::uint32_t x, std::uint32_t y) static { return (x / (side / 2U)) + (2U * (y / (side / 2U))); };
        const auto later = [&](std::uint32_t x, std::uint32_t y) {
            const auto [red, green, blue, alpha] = portrait(x, y);
            return quarter(x, y) == replaced ? coded(230, 230, 230) : std::array{red + 6.0F / 255, green + 6.0F / 255, blue + 6.0F / 255, alpha};
        };
        const auto stroke = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{quarter(x, y) == stroked ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto dance = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{0.0F, quarter(x, y) == still ? 0.0F : 4.0F, 1.0F, 0.0F}; });
        const auto painted = picture_field(stroke);
        const imaging_codec_measurement speed{.quantity = imaging_codec_quantity_motion};
        constexpr std::array knots{field_knot{.at = 2, .value = {0, 0, 0, 0}}, field_knot{.at = 2, .value = {1, 1, 1, 1}}};
        const std::array fields{
            field_node{.type = field_kind_picture, .control_count = 0U, .record = &painted, .controls = nullptr},
            field_node{.type = field_kind_added, .control_count = 0U, .record = &speed, .controls = nullptr}
        };
        const auto following = [](std::uint32_t field, std::size_t offset, std::uint32_t lanes, field_response response) static {
            return field_control{
                .response = response, .field = field, .lane = field_lane_x, .reach = field_reach_piece, .offset = static_cast<std::uint32_t>(offset), .lanes = lanes, .scalar = parameter_scalar_float32
            };
        };
        const std::array controls{
            following(1U, offsetof(imaging_codec_stream, damage.heals), 1U, {}),
            following(2U,
                offsetof(imaging_codec_stream, damage.corrections),
                2U,
                {.knots = {.first = knots.data(), .count = knots.size(), .offset = 0U}, .blend = field_blend_step, .measure = field_measure_value})
        };
        auto clip = lossless();
        const auto chain = lowered({.fields = fields.data(),
                                       .field_count = fields.size(),
                                       .controls = controls.data(),
                                       .control_count = controls.size(),
                                       .added = imaging_codec_measurement_type(),
                                       .added_count = 1U,
                                       .extent = {float{side}, float{side}}},
            &clip.stream);
        play(stage, clip, {{imaging_codec_role_picture, stage.plane(portrait)}});
        clip.fields = chain.data();
        check_each(played(stage, clip, {{imaging_codec_role_picture, stage.plane(later)}, {imaging_codec_role_drag, dance}, {imaging_codec_role_followed, stroke}}),
            [&](std::uint32_t x, std::uint32_t y) { return quarter(x, y) == dragged ? portrait(x, std::min(y + 4U, side - 1U)) : later(x, y); });
    }
}

TEST_CASE("A block side that is no power of two is refused by name, with the nearest one below it", "[media]") {
    auto clip = lossless();
    clip.stream.partition.largest = 24U;
    const scheduling_request request{.width = side, .height = side, .held = 1ULL << std::uint32_t{imaging_codec_role_picture}};
    scheduling_refusal refusal{};
    CHECK(imaging_codec_plan(&clip, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "stream.partition.largest");
    CHECK(refusal.most == 16.0);
}

// --- [JPEG]

TEST_CASE("Quality scales the steps of a camera, and those of Annex K where it states none, as the Independent JPEG Group does", "[gpu][media]") {
    const auto [quality, stated, step] = GENERATE(table<int, std::uint8_t, double>({{50, 80, 80}, {25, 40, 80}, {75, 160, 80}, {20, 0, 40}}));
    CAPTURE(quality, stated);
    @autoreleasepool {
        constexpr std::uint32_t width = 48U;
        const auto code = [](std::uint32_t x, std::uint32_t) static { return 60.0 + (26.0 * (x / 8U)); };
        imaging_jpeg_copy copy{.save = {.coding = {.quality = quality, .color = jpeg_color_code_luminance, .steps = {}}, .left = 0U, .top = 0U}, .width = 0U, .height = 0U};
        std::ranges::fill(copy.save.coding.steps, stated);
        const auto pixels = saved({width, 8U}, std::span{&copy, 1UZ}, code);
        std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t at) {
            const auto given = code(static_cast<std::uint32_t>(at % width), 0U);
            CAPTURE(given);
            CHECK_THAT(pixels[at], Catch::Matchers::RangeEquals(gray(128 + (step / 8 * std::nearbyint(8 * (given - 128) / step))), test::Tolerance{1e-5}));
        });
    }
}

TEST_CASE("A crop between two saves moves the grid of the second with the corner it leaves", "[gpu][media]") {
    constexpr std::uint32_t width = 64U;
    constexpr std::uint32_t height = 32U;
    constexpr std::uint32_t left = 5U;
    constexpr std::uint32_t top = 3U;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto light = [](std::uint32_t x, std::uint32_t y) static { return (x * 37U + y * 59U + x * y) % 256U; };
        const imaging_jpeg_copy whole{.save = {.coding = {.quality = 20, .color = jpeg_color_code_luminance, .steps = {}}, .left = 0U, .top = 0U}, .width = 0U, .height = 0U};
        auto cropped = whole;
        cropped.save.left = left;
        cropped.save.top = top;
        const auto once = saved(stage, std::array{whole}, light);
        const auto twice = saved(stage, std::array{whole, cropped}, light);
        const auto corner =
            saved(stage, std::array{whole}, [&](std::uint32_t x, std::uint32_t y) { return 255.0 * once[(std::size_t{std::min(y + top, height - 1U)} * width) + std::min(x + left, width - 1U)][0]; });
        std::ranges::for_each(std::views::indices(56U * 24U), [&](std::size_t at) {
            const auto x = at % 56U;
            const auto y = at / 56U;
            CAPTURE(x, y);
            CHECK_THAT(twice[((y + top) * width) + x + left], Catch::Matchers::RangeEquals(corner[(y * width) + x], test::Tolerance{1e-5}));
        });
    }
}

}
