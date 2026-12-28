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
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "client.h"
#include "graphics/effects/effect.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/fields/lowering.h"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

namespace effects {

using imaging::Image;
using imaging::Light_moments;
using imaging::with_image;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr shading_color_encoding linear_light{.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_linear};

constexpr effect_placement everywhere{
    .mix = 1.0F,
    .masked = 0U,
    .keeps_reach = 0U,
    .reads = effect_most_reads,
    .blending = {.mode = blending_mode_code_normal, .space = blending_space_code_display, .white = 1.0F, .grey = 0.0F, .latitude = 0.0F, .luminance = {}},
    .margin = {},
    .spread = {},
    .time = 0.0F,
    .shutter = 0.0F,
    .pixel = 1.0F,
    .encoding = linear_light,
    .image = 0U,
    .chain = 0U
};

struct Placed {
    std::vector<std::byte> bytes;
    std::vector<id<MTLTexture>> pictures;

    explicit Placed(const effect_placement& placement)
        : bytes{std::from_range, std::as_bytes(std::span{&placement, 1UZ})} {}

    static auto masked(effect_placement placement, id<MTLTexture> mask, packed_float4 part = {0.0F, 0.0F, 1.0F, 1.0F}) -> Placed {
        const field_picture picture{
            .picture = {.texture = (__bridge void*)mask, .path = nullptr, .content = field_picture_content_data, .form = field_picture_form_single, .slot = 0U},
            .place = {.basis = field_basis_frame, .origin = {}, .turn = {}},
            .extent = {},
            .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
            .fit = picture_fit_stretched,
            .sampling = field_sampling_linear,
            .texel = {},
            .layer = 0.0F
        };
        const field_node node{.type = field_kind_picture, .control_count = 0U, .record = &picture, .controls = nullptr};
        const field_control control{
            .response = {},
            .field = 1U,
            .lane = field_lane_w,
            .reach = field_reach_texel,
            .offset = offsetof(effect_placement, mix),
            .lanes = 1U,
            .scalar = parameter_scalar_float32,
            .rows = 0U,
            .row = 0U
        };
        const field_graph graph{.fields = &node, .field_count = 1U, .controls = &control, .control_count = 1U};
        const field_picture_slot* slot{};
        const auto lowered = [&](std::span<std::byte> room) {
            const field_storage storage{
                .record = &placement, .lists = nullptr, .list_count = 0U, .bytes = room.empty() ? nullptr : room.data(), .capacity = room.size(), .pictures = &slot, .picture_capacity = 1U
            };
            const auto found = field_graph_lower(&graph, &storage);
            REQUIRE(found.refusal == field_refusal_none);
            return std::size_t{found.bytes};
        };
        std::vector<std::byte> chain(lowered({}));
        lowered(chain);
        placement.chain = sizeof(effect_placement) + sizeof(effect_picture_part);
        placement.masked = 1U;
        const effect_picture_part shown{.area = part, .texels = 0U, .width = 0U, .height = 0U, .lanes = 4U};
        Placed placed{placement};
        placed.bytes.append_range(std::as_bytes(std::span{&shown, 1UZ}));
        placed.bytes.append_range(chain);
        placed.pictures.push_back(mask);
        return placed;
    }
};

auto drawn(const Image& image, std::string effect, const auto& record, id<MTLTexture> picture, const Placed& placed, id<MTLTexture> levels = nil) -> std::vector<std::array<float, 4>> {
    const auto handles = placed.pictures.empty() ? std::vector<MTLResourceID>(1UZ)
                                                 : placed.pictures | std::views::transform([](id<MTLTexture> bound) static { return bound.gpuResourceID; }) | std::ranges::to<std::vector>();
    std::vector<test::metal::Texture_binding> textures{{.index = 1, .texture = picture}};
    textures.append_range(levels != nil ? std::vector<test::metal::Texture_binding>{{.index = 2, .texture = levels}} : std::vector<test::metal::Texture_binding>{});
    return image.pass(
        {.entry = std::move(effect) + (placed.pictures.empty() ? "" : "_varied"),
            .buffers =
                {{.index = 0, .buffer = checked(image.gpu.upload(placed.bytes))},
                    {.index = 1, .buffer = image.uniform(record)},
                    {.index = 2, .buffer = image.uniform(std::uint64_t{})},
                    {.index = 3, .buffer = checked(image.gpu.upload(handles))}},
            .textures = std::move(textures),
            .indirect_resources = {std::from_range, placed.pictures}});
}

auto drawn(const Image& image, std::string effect, const auto& record, id<MTLTexture> picture, const effect_placement& placement = everywhere) -> std::vector<std::array<float, 4>> {
    return drawn(image, std::move(effect), record, picture, Placed{placement});
}

auto level(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

auto all(std::size_t count, float light) {
    return Catch::Matchers::RangeEquals(
        std::vector<std::array<float, 4>>(count, level(light)), [](const auto& actual, const auto& expected) static { return std::ranges::equal(actual, expected, test::Tolerance{1e-4}); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A masked move and a masked blur leave every bit of a 32-bit picture beyond the mask as it was", "[gpu][effects]") {
    constexpr NSUInteger side = 32;
    with_image(side, side, [](const Image& image) static {
        const auto height = [](std::size_t x, std::size_t y) static { return level(1.0F + 0x1p-20F * static_cast<float>((x * 37U + y * 101U) % 4096U)); };
        const auto masked = [](std::size_t x, std::size_t y) static { return x >= 8U && x < 24U && y >= 8U && y < 24U; };
        const auto mask = image.plane(side, side, [&](std::size_t x, std::size_t y) { return std::array{0.0F, 0.0F, 0.0F, masked(x, y) ? 1.0F : 0.0F}; });
        const auto limited = Placed::masked(everywhere, mask);
        const auto moved = drawn(image, "Client_shift", Client_shift{.travel = {3.0F, 0.0F}}, image.plane(side, side, height), limited);
        const auto blurred = drawn(image, "Client_blur", Client_blur{.along = {2.0F, 0.0F}, .across = {0.0F, 2.0F}}, image.plane(moved, side), limited);
        image.each_pixel(blurred, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            const bool beyond = x < 7U || x > 24U || y < 7U || y > 24U;
            CHECK((!beyond || texel == height(x, y)));
        });
        CHECK(std::ranges::count_if(std::views::indices(side * side), [&](std::size_t at) { return blurred[at] != height(at % side, at / side); }) > 128);
    });
}

TEST_CASE("Half a limit halves the reach of a move, and mixes the finished picture where the reach is kept", "[gpu][effects]") {
    const auto keeps_reach = GENERATE(0U, 1U);
    CAPTURE(keeps_reach);
    with_image(32, 4, [&](const Image& image) {
        const auto light = [](std::size_t x) static { return static_cast<float>(x * x) / 1024.0F; };
        auto placement = everywhere;
        placement.mix = 0.5F;
        placement.keeps_reach = keeps_reach;
        const auto found = drawn(image, "Client_shift", Client_shift{.travel = {8.0F, 0.0F}}, image.plane(32, 4, [&](std::size_t x, std::size_t) { return level(light(x)); }), placement);
        image.each_pixel(found, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            const auto want = keeps_reach == 0U ? light(x + 4U) : 0.5F * (light(x) + light(x + 8U));
            CHECK((x >= 23U || std::abs(texel[0] - want) < 1e-4F));
        });
    });
}

TEST_CASE("An effect that takes the mask for its own pixel is limited once", "[gpu][effects]") {
    with_image(4, 4, [](const Image& image) static {
        auto placement = everywhere;
        placement.mix = 0.5F;
        const auto found = drawn(image, "Client_added", Client_added{.light = 1.0F}, image.solid(level(0.25F), 4, 4), placement);
        CHECK_THAT(found, all(16U, 0.75F));
    });
}

TEST_CASE("Light an effect throws past its layer stays in the margin under the next effect, and ends where it was said to", "[gpu][effects]") {
    constexpr NSUInteger side = 32;
    with_image(side, side, [](const Image& image) static {
        auto thrown = everywhere;
        thrown.margin = {8.0F, 8.0F, 8.0F, 8.0F};
        thrown.spread = {4.0F, 2.0F};
        auto kept = thrown;
        kept.spread = {};
        const auto lit = drawn(image, "Client_flood", Client_flood{.light = {1.0F, 1.0F, 1.0F, 1.0F}}, image.solid(level(0.25F), side, side), thrown);
        const auto dimmed = drawn(image, "Client_gain", Client_gain{.gain = 0.5F}, image.plane(lit, side), kept);
        image.each_pixel(dimmed, [](std::size_t x, std::size_t y, const auto& texel) static {
            CAPTURE(x, y);
            const bool layer = x >= 8U && x < 24U && y >= 8U && y < 24U;
            const bool reached = x >= 4U && x < 28U && y >= 6U && y < 26U;
            CHECK(texel == level(layer ? 0.5F : reached ? 1.0F : 0.25F));
        });
    });
}

TEST_CASE("A limit reads its own part of a packed image and nothing beside it", "[gpu][effects]") {
    const auto [first, want] = GENERATE(table<float, float>({{0.0F, 0.5F}, {0.5F, 0.25F}}));
    CAPTURE(first);
    with_image(8, 8, [&](const Image& image) {
        const auto packed = image.plane(8, 4, [](std::size_t x, std::size_t) static { return std::array{0.0F, 0.0F, 0.0F, x < 4U ? 1.0F : 0.0F}; });
        const auto found = drawn(image, "Client_gain", Client_gain{.gain = 2.0F}, image.solid(level(0.25F), 8, 8), Placed::masked(everywhere, packed, {first, 0.0F, 0.5F, 1.0F}));
        CHECK_THAT(found, all(64U, want));
    });
}

TEST_CASE("A slanted softening has the width and the slant asked for, from mip levels as from single reads", "[gpu][effects]") {
    constexpr NSUInteger side = 128;
    constexpr double wide = 8.0;
    constexpr double narrow = 3.0;
    const auto leveled = GENERATE(false, true);
    const auto angle = GENERATE(0.0, 0.5);
    CAPTURE(leveled, angle);
    with_image(side, side, [&](const Image& image) {
        const auto cosine = std::cos(angle);
        const auto sine = std::sin(angle);
        const auto spot = std::views::indices(side * side) | std::views::transform([](std::size_t at) static {
            const auto distance = std::hypot(static_cast<double>(at % side) - 64.0, static_cast<double>(at / side) - 64.0);
            const auto light = static_cast<float>(std::exp(-distance * distance / 18.0));
            return std::array{light, light, light, light};
        }) | std::ranges::to<std::vector>();
        const auto picture = image.plane(spot, side);
        const Client_blur record{.along = {static_cast<float>(wide * cosine), static_cast<float>(wide * sine)}, .across = {static_cast<float>(-narrow * sine), static_cast<float>(narrow * cosine)}};
        const id<MTLTexture> levels = leveled ? image.leveled("imaging_downsample", image.uniform(Imaging_downsample{.restraint = 0.0F}), picture) : nil;
        const auto before = Light_moments::of(spot, side);
        const auto after = Light_moments::of(drawn(image, "Client_blur", record, picture, Placed{everywhere}, levels), side);
        CHECK_THAT(after.light, Catch::Matchers::WithinRel(before.light, 0.02));
        CHECK_THAT(after.across, Catch::Matchers::WithinAbs(before.across, 0.2));
        CHECK_THAT(after.down, Catch::Matchers::WithinAbs(before.down, 0.2));
        CHECK_THAT(after.wide - before.wide, Catch::Matchers::WithinAbs(wide * wide * cosine * cosine + narrow * narrow * sine * sine, 0.07 * wide * wide));
        CHECK_THAT(after.high - before.high, Catch::Matchers::WithinAbs(wide * wide * sine * sine + narrow * narrow * cosine * cosine, 0.07 * wide * wide));
        CHECK_THAT(after.lean - before.lean, Catch::Matchers::WithinAbs((wide * wide - narrow * narrow) * cosine * sine, 0.07 * wide * wide));
    });
}

TEST_CASE("Half of a multiplied light is the same light on every screen", "[gpu][effects]") {
    const auto encoding = GENERATE(values<shading_color_encoding>(
        {{shading_color_primaries_rec709, shading_color_transfer_srgb},
            {shading_color_primaries_display_p3, shading_color_transfer_srgb},
            {shading_color_primaries_rec709, shading_color_transfer_linear},
            {shading_color_primaries_rec2020, shading_color_transfer_linear}}));
    CAPTURE(encoding.primaries, encoding.transfer);
    with_image(2, 2, [&](const Image& image) {
        constexpr std::array under{0.5F, 0.25F, 0.125F};
        constexpr std::array over{0.25F, 0.5F, 0.75F};
        const auto light = [](const std::array<float, 3>& color) static { return Client_flood{.light = {color[0], color[1], color[2], 1.0F}}; };
        const auto encoded = [](double value) static { return value <= 0.0031308 ? 12.92 * value : 1.055 * std::pow(value, 1.0 / 2.4) - 0.055; };
        const auto decoded = [](double value) static { return value <= 0.04045 ? value / 12.92 : std::pow((value + 0.055) / 1.055, 2.4); };
        auto shown = everywhere;
        shown.encoding = encoding;
        auto placement = shown;
        placement.mix = 0.5F;
        placement.blending.mode = blending_mode_code_multiply;
        const auto backdrop = drawn(image, "Client_flood", light(under), image.solid(level(0.0F), 2, 2), shown);
        const auto multiplied = drawn(image, "Client_flood", light(over), image.plane(backdrop, 2), placement);
        const auto read = drawn(image, "Client_reading", Client_reading{.exposure = 1.0F}, image.plane(multiplied, 2), shown);
        std::ranges::for_each(std::views::zip(std::span{read.front()}.first(3), under, over), [&](const auto& channel) {
            const auto [found, below, above] = channel;
            CHECK_THAT(found, Catch::Matchers::WithinAbs(0.5 * double{below} + 0.5 * decoded(encoded(double{below}) * encoded(double{above})), 1e-4));
        });
    });
}

}
