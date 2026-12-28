#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/imaging/video/codecs.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/status.h"
#include "graphics/session/session.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "metal/buffer.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 32U;
constexpr float interval = 1.0F / 60.0F;
constexpr test::Tolerance codes{3.01 / 255};

struct Given {
    imaging_codec_role role;
    id<MTLTexture> _Nonnull texture;
};

struct Shown_clip {
    Operation_stage stage{side, side};
    std::unique_ptr<graphics_stream, std::constant_wrapper<graphics_stream_destroy>> stream{graphics_stream_create()};

    auto frame(const imaging_codec& clip, std::initializer_list<Given> given) const -> std::vector<std::array<float, 4>> {
        std::array<graphics_resource, imaging_codec_role_followed + 1U> resources{};
        std::ranges::for_each(given, [&](const Given& one) { resources.at(one.role).object = one.texture; });
        const auto held = std::ranges::fold_left(given, std::uint64_t{}, [](std::uint64_t bits, const Given& one) static { return bits | (1ULL << std::uint32_t{one.role}); });
        const graphics_operation operation{
            .planner = graphics::scheduling::planner_of(imaging_codec_plan),
            .record = &clip,
            .request = {.width = side, .height = side, .held = held},
            .resources = resources.data(),
            .resource_count = resources.size(),
            .stream = stream.get()
        };
        REQUIRE(graphics_session_run(stage.session.get(), &operation, 1U, nullptr, nullptr) == scheduling_status_done);
        return texels((__bridge id<MTLTexture>)graphics_stream_resource_read(stream.get(), imaging_codec_role_shown));
    }

private:
    auto texels(id<MTLTexture> _Nullable shown) const -> std::vector<std::array<float, 4>> {
        REQUIRE(shown.pixelFormat == MTLPixelFormatRGBA16Float);
        constexpr NSUInteger row = side * sizeof(std::array<_Float16, 4>);
        const id<MTLBuffer> read = [stage.device newBufferWithLength:side * row options:MTLResourceStorageModeShared];
        const id<MTLCommandBuffer> commands = [[stage.device newCommandQueue] commandBuffer];
        const id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:shown
                         sourceSlice:0U
                         sourceLevel:0U
                        sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                          sourceSize:MTLSizeMake(side, side, 1U)
                            toBuffer:read
                   destinationOffset:0U
              destinationBytesPerRow:row
            destinationBytesPerImage:side * row];
        [blit endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        REQUIRE(commands.error == nil);
        return test::metal::buffer_span<const std::array<_Float16, 4>>(read) | std::views::transform([](const std::array<_Float16, 4>& texel) static {
            return std::array{static_cast<float>(texel[0]), static_cast<float>(texel[1]), static_cast<float>(texel[2]), static_cast<float>(texel[3])};
        }) | std::ranges::to<std::vector>();
    }
};

auto coded(std::uint32_t first, std::uint32_t second, std::uint32_t third) -> std::array<float, 4> {
    return {static_cast<float>(first) / 255, static_cast<float>(second) / 255, static_cast<float>(third) / 255, 1};
}

auto portrait(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return coded(40 + 4 * x + 2 * y, 200 - 3 * x, 90 + 2 * y); }

auto next_shot(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return coded(220 - 3 * x - 4 * y, 30 + 5 * x, 60 + x + 3 * y); }

auto lossless() -> imaging_codec {
    constexpr motion_field pixels{.across = {1, 0}, .down = {0, 1}, .span = -interval, .moment = 0, .confident = 1U, .fit = picture_fit_stretched};
    return {
        .stream =
            {.motion = {.field = pixels, .pace = 1, .known = 0.25F, .unknown = imaging_codec_unknown_motion_still},
                .drag = {.field = pixels, .pace = 1, .known = 0.25F, .unknown = imaging_codec_unknown_motion_kept},
                .partition = {.largest = 16U, .smallest = 8U, .spread = 0.5F, .precision = 4, .form = 0},
                .damage = {},
                .correction = {.quality = 100, .color = jpeg_color_code_ratio444, .steps = {}},
                .tolerance = 8,
                .smoothing = 0,
                .interval = interval,
                .time = 0,
                .group = 0U,
                .frame = 1U},
        .fields = nullptr
    };
}

auto moving(const Shown_clip& clip, float across, float down = 0, float confidence = 1) -> id<MTLTexture> {
    return clip.stage.plane([=](std::uint32_t, std::uint32_t) { return std::array{across, down, confidence, 0.0F}; });
}

auto picture_field(id<MTLTexture> _Nonnull picture) -> field_picture {
    return {
        .picture = {.texture = (__bridge void*)picture, .path = nullptr, .content = field_picture_content_data, .slot = 0U},
        .place = {},
        .extent = {},
        .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
        .fit = picture_fit_stretched,
        .sampling = field_sampling_nearest,
        .texel = {}
    };
}

auto lowered(imaging_codec_stream& stream, const field_node& node, const field_control& control) -> std::vector<std::max_align_t> {
    const field_graph graph{
        .fields = &node, .field_count = 1U, .controls = &control, .control_count = 1U, .added = imaging_codec_measurement_type(), .added_count = 1U, .extent = {float{side}, float{side}}
    };
    const auto lower = [&](std::span<std::max_align_t> chain) {
        const field_storage storage{.record = &stream, .bytes = chain.data(), .capacity = chain.size_bytes()};
        const auto answer = field_graph_lower(&graph, &storage);
        REQUIRE(answer.refusal == field_refusal_none);
        return answer.bytes;
    };
    std::vector<std::max_align_t> chain(lower({}) / sizeof(std::max_align_t) + 1U);
    lower(chain);
    return chain;
}

auto check_each(std::span<const std::array<float, 4>> shown, auto expected, test::Tolerance tolerance = codes) -> void {
    std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
        const auto x = at % side;
        const auto y = at / side;
        CAPTURE(x, y);
        CHECK_THAT(shown[at], Catch::Matchers::RangeEquals(std::array<float, 4>{expected(x, y)}, tolerance));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [TWO_CLIPS]

TEST_CASE("A picture held still is dragged by the motion of another clip, of its own size and rate, though every correction arrives", "[gpu][media]") {
    const auto [pace, travel] = GENERATE(table<float, std::uint32_t>({{1.0F, 4U}, {0.5F, 2U}, {0.0F, 0U}}));
    CAPTURE(pace);
    @autoreleasepool {
        const Shown_clip shown{};
        const auto still = shown.stage.plane(portrait);
        const auto dance = shown.stage.plane({.width = side / 2U, .height = side / 4U}, [](std::uint32_t, std::uint32_t) static { return std::array{2.0F, 0.0F, 1.0F, 0.0F}; });
        auto clip = lossless();
        clip.stream.drag.pace = pace;
        shown.frame(clip, {{imaging_codec_role_picture, still}});
        check_each(
            shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, dance}}), [&](std::uint32_t x, std::uint32_t y) { return portrait(std::min(x + travel, side - 1U), y); });
    }
}

TEST_CASE("A cut of the other clip keeps its movement going, and a cut of the picture shows the next shot where that is not lost", "[gpu][media]") {
    const auto lost = GENERATE(0.0F, 1.0F);
    CAPTURE(lost);
    @autoreleasepool {
        const Shown_clip shown{};
        const auto still = shown.stage.plane(portrait);
        auto clip = lossless();
        clip.stream.damage.pictures = {lost, lost};
        shown.frame(clip, {{imaging_codec_role_picture, still}});
        shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, moving(shown, 4)}});
        const auto past = moving(shown, 0, 0, -1);
        check_each(shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, past}}),
            [](std::uint32_t x, std::uint32_t y) static { return portrait(std::min(x + 8U, side - 1U), y); });
        clip.stream.frame = 0U;
        check_each(shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(next_shot)}, {imaging_codec_role_drag, past}}),
            [lost](std::uint32_t x, std::uint32_t y) { return lost > 0 ? portrait(std::min(x + 12U, side - 1U), y) : next_shot(x, y); });
    }
}

TEST_CASE("A pan slower than a step of its vectors moves the old picture once the steps it lost add up", "[gpu][media]") {
    constexpr auto pictures = 5;
    @autoreleasepool {
        const Shown_clip shown{};
        const auto still = shown.stage.plane(portrait);
        const auto pan = moving(shown, 1.0F / pictures);
        auto clip = lossless();
        clip.stream.partition.precision = 1;
        shown.frame(clip, {{imaging_codec_role_picture, still}});
        std::ranges::for_each(std::views::indices(pictures - 1), [&](int) { shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, pan}}); });
        check_each(
            shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, pan}}), [](std::uint32_t x, std::uint32_t y) static { return portrait(std::min(x + 1U, side - 1U), y); });
    }
}

// --- [LOSS_AND_HEALING]

TEST_CASE("A stream that loses nothing shows its picture, whatever stood there before", "[gpu][media]") {
    @autoreleasepool {
        const Shown_clip shown{};
        auto clip = lossless();
        shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(next_shot)}});
        check_each(shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(portrait)}, {imaging_codec_role_motion, moving(shown, 3, 1)}}), portrait);
    }
}

TEST_CASE("With every correction lost, blocks arrive where the picture changes past their own detail, and the rest keep the old one", "[gpu][media]") {
    @autoreleasepool {
        const Shown_clip shown{};
        const auto changes = [](std::uint32_t x) static { return x >= side / 2U; };
        const auto arriving = [&](std::uint32_t x, std::uint32_t y) { return changes(x) ? coded(230, 230, 230) : portrait(x, y); };
        const auto shifted = [&](std::uint32_t x, std::uint32_t y) {
            const auto [red, green, blue, alpha] = arriving(x, y);
            return changes(x) ? arriving(x, y) : std::array{red + 4.0F / 255, green, blue, alpha};
        };
        auto clip = lossless();
        clip.stream.damage.corrections = {1, 1};
        shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(portrait)}});
        check_each(shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(shifted)}}), arriving);
    }
}

TEST_CASE("Blocks heal under a painted stroke, and tear on where the paint ends", "[gpu][media]") {
    @autoreleasepool {
        const Shown_clip shown{};
        const auto painted = [](std::uint32_t x) static { return x < side / 2U; };
        const auto still = shown.stage.plane(portrait);
        const auto stroke = shown.stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{painted(x) ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto picture = picture_field(stroke);
        auto clip = lossless();
        const auto chain = lowered(clip.stream,
            {.type = field_kind_picture, .control_count = 0U, .record = &picture, .controls = nullptr},
            {.response = {}, .field = 1U, .lane = field_lane_x, .reach = field_reach_piece, .offset = offsetof(imaging_codec_stream, damage.heals), .lanes = 1U, .scalar = parameter_scalar_float32});
        shown.frame(clip, {{imaging_codec_role_picture, still}});
        clip.fields = chain.data();
        check_each(shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, moving(shown, 4)}, {imaging_codec_role_followed, stroke}}),
            [&](std::uint32_t x, std::uint32_t y) { return painted(x) ? portrait(x, y) : portrait(std::min(x + 4U, side - 1U), y); });
    }
}

TEST_CASE("Corrections are lost only where the other clip moves", "[gpu][media]") {
    @autoreleasepool {
        const Shown_clip shown{};
        const auto dances = [](std::uint32_t x) static { return x >= side / 2U; };
        const auto brighter = [](std::uint32_t x, std::uint32_t y) static {
            const auto [red, green, blue, alpha] = portrait(x, y);
            return std::array{red + 6.0F / 255, green + 6.0F / 255, blue + 6.0F / 255, alpha};
        };
        const auto dance = shown.stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{0.0F, dances(x) ? 4.0F : 0.0F, 1.0F, 0.0F}; });
        const imaging_codec_measurement speed{.quantity = imaging_codec_quantity_motion};
        constexpr std::array knots{field_knot{.at = 2, .value = {0, 0, 0, 0}}, field_knot{.at = 2, .value = {1, 1, 1, 1}}};
        auto clip = lossless();
        const auto chain = lowered(clip.stream,
            {.type = field_kind_added, .control_count = 0U, .record = &speed, .controls = nullptr},
            {.response = {.knots = {.first = knots.data(), .count = knots.size(), .offset = 0U}, .blend = field_blend_step, .measure = field_measure_value},
                .field = 1U,
                .lane = field_lane_x,
                .reach = field_reach_piece,
                .offset = offsetof(imaging_codec_stream, damage.corrections),
                .lanes = 2U,
                .scalar = parameter_scalar_float32});
        shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(portrait)}});
        clip.fields = chain.data();
        check_each(shown.frame(clip, {{imaging_codec_role_picture, shown.stage.plane(brighter)}, {imaging_codec_role_drag, dance}}),
            [&](std::uint32_t x, std::uint32_t y) { return dances(x) ? portrait(x, std::min(y + 4U, side - 1U)) : brighter(x, y); });
    }
}

TEST_CASE("Recovery returns every pixel by the share its rate gives the time between pictures", "[gpu][media]") {
    @autoreleasepool {
        const Shown_clip shown{};
        const auto still = shown.stage.plane(portrait);
        auto clip = lossless();
        clip.stream.damage.recovery = std::numbers::ln2_v<float> / interval;
        shown.frame(clip, {{imaging_codec_role_picture, still}});
        check_each(shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, moving(shown, 4)}}), [](std::uint32_t x, std::uint32_t y) static {
            auto between = portrait(std::min(x + 4U, side - 1U), y);
            std::ranges::transform(between, portrait(x, y), between.begin(), [](float torn, float clean) static { return 0.5F * (torn + clean); });
            return between;
        });
    }
}

// --- [BLOCKS]

TEST_CASE("Blocks tear along their own sides, or along the edge of what they carry", "[gpu][media]") {
    const auto [form, tear] = GENERATE(table<float, std::uint32_t>({{0.0F, 16U}, {1.0F, 12U}}));
    CAPTURE(form);
    @autoreleasepool {
        const Shown_clip shown{};
        const auto face = [](std::uint32_t x, std::uint32_t y) static { return x < 12U ? coded(200, 2 * y, 40) : coded(40, 2 * y, 200); };
        const auto still = shown.stage.plane(face);
        const auto dance = shown.stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{0.0F, x < 16U ? 4.0F : 0.0F, 1.0F, 0.0F}; });
        auto clip = lossless();
        clip.stream.partition.smallest = 16U;
        clip.stream.partition.form = form;
        shown.frame(clip, {{imaging_codec_role_picture, still}});
        check_each(shown.frame(clip, {{imaging_codec_role_picture, still}, {imaging_codec_role_drag, dance}}),
            [&](std::uint32_t x, std::uint32_t y) { return x < tear ? face(x, std::min(y + 4U, side - 1U)) : face(x, y); });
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

}
