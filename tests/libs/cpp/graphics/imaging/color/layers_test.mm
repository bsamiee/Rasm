#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/imaging/masks/chains.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/layers.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/fields/values.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double fp32_tolerance = 2e-6;

constexpr packed_float3 rec709{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
constexpr Blending_parameters scene_light{.mode = blending_mode_code_normal, .space = blending_space_code_scene_linear, .white = 1, .grey = 0.18F, .latitude = 0, .luminance = rec709};
constexpr Blending_parameters signal{.mode = blending_mode_code_normal, .space = blending_space_code_signal, .white = 1, .grey = 0, .latitude = 0, .luminance = rec709};

// --- [TYPES] ---------------------------------------------------------------------------

struct Layering {
    float opacity{1};
    Pixel_alpha_composition_mode_code alpha{pixel_alpha_composition_mode_code_src_over};
    Blending_parameters space{signal};
    id<MTLTexture> _Nullable mask{};
    id<MTLTexture> _Nullable transmission{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto blending(Blending_parameters space, Blending_mode_code mode) -> Blending_parameters {
    space.mode = mode;
    return space;
}

constexpr auto luminance = [](const auto& rgb) static { return 0.3F * rgb[0] + 0.59F * rgb[1] + 0.11F * rgb[2]; };

auto layer_of(id<MTLTexture> _Nullable picture, Blending_mode_code mode, const Layering& by = {}) -> Layer_parameters {
    const auto handle = [](id<MTLTexture> _Nullable texture) static { return texture == nil ? metal_table_texture{} : std::bit_cast<metal_table_texture>(texture.gpuResourceID); };
    return {
        .picture = handle(picture),
        .transmission = handle(by.transmission),
        .mask = handle(by.mask),
        .blending = blending(by.space, mode),
        .opacity = by.opacity,
        .alpha = by.alpha,
        .fields = 0U,
        .seed = 7,
        .placed = 0,
        .corner = 0,
        .frame = {},
        .crop_middle = {},
        .crop_size = {}
    };
}

auto ground_of(id<MTLTexture> _Nonnull picture) -> Layer_parameters { return layer_of(picture, blending_mode_code_normal, {.alpha = pixel_alpha_composition_mode_code_src}); }

auto pane(Layer_parameters layer, metal_packed_float3x2 frame) -> Layer_parameters {
    layer.placed = 1;
    layer.frame = frame;
    layer.crop_middle = {0.5F, 0.5F};
    layer.crop_size = {1, 1};
    return layer;
}

auto drawn(const Image& image, std::span<const Layer_parameters> layers, std::vector<id<MTLAllocation>> reads) -> std::vector<std::array<float, 4>> {
    const auto target = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
    const std::vector<test::metal::Buffer_binding> records{
        {.buffer = checked(image.gpu.upload(layers))},
        {.index = 1, .buffer = image.uniform(std::array{static_cast<std::uint32_t>(image.extent.width), static_cast<std::uint32_t>(image.extent.height)})}
    };
    return image.read(target,
        std::array{Step{test::metal::Render_pass{
            .colors = {{.texture = target}},
            .draws = {
                {.vertex_entry = "imaging_layer_corners",
                    .fragment_entry = "imaging_layer",
                    .vertex_buffers = records,
                    .fragment_buffers = records,
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4,
                    .instance_count = layers.size(),
                    .indirect_resources = std::move(reads)}
            }
        }}});
}

auto composite(const Image& image, id<MTLTexture> _Nonnull backdrop, id<MTLTexture> _Nonnull source, Blending_mode_code mode, const Layering& by = {}) -> std::vector<std::array<float, 4>> {
    auto reads = std::vector<id<MTLAllocation>>{backdrop, source};
    std::ranges::copy_if(std::array{by.mask, by.transmission}, std::back_inserter(reads), [](id<MTLTexture> _Nullable texture) static { return texture != nil; });
    return drawn(image, std::array{ground_of(backdrop), layer_of(source, mode, by)}, std::move(reads));
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Separable blends follow their channel laws on both sides of half intensity", "[gpu][color]") {
    static constexpr auto overlay = [](double under, double over) static { return under + (2 * over - 1) * std::min(under, 1 - under); };
    static constexpr auto dodge = [](double under, double over) static { return under <= 0 ? 0.0 : under + over >= 1 ? 1.0 : under / (1 - over); };
    static constexpr auto burn = [](double under, double over) static { return 1 - dodge(1 - under, 1 - over); };
    const auto [mode, evaluate] = GENERATE(table<Blending_mode_code, double (*)(double, double)>(
        {{blending_mode_code_multiply, [](double under, double over) { return under * over; }},
            {blending_mode_code_screen, [](double under, double over) { return 1 - (1 - under) * (1 - over); }},
            {blending_mode_code_overlay, overlay},
            {blending_mode_code_hard_light, [](double backdrop, double source) { return overlay(source, backdrop); }},
            {blending_mode_code_soft_light,
                [](double under, double over) {
                    const auto x = under - 0.25;
                    const auto lifted = x < 0 ? 0.5 + x + 16 * x * x * x : std::sqrt(under);
                    return over < 0.5 ? std::lerp(under * under, under, 2 * over) : std::lerp(under, lifted, 2 * over - 1);
                }},
            {blending_mode_code_darken, [](double under, double over) { return std::min(under, over); }},
            {blending_mode_code_lighten, [](double under, double over) { return std::max(under, over); }},
            {blending_mode_code_color_dodge, dodge},
            {blending_mode_code_color_burn, burn},
            {blending_mode_code_difference, [](double under, double over) { return std::abs(over - under); }},
            {blending_mode_code_exclusion, [](double under, double over) { return std::lerp(under, 1 - under, over); }},
            {blending_mode_code_add, [](double under, double over) { return under + over; }},
            {blending_mode_code_subtract, [](double under, double over) { return under - over; }},
            {blending_mode_code_divide, [](double under, double over) { return over > 0 ? under / over : under; }},
            {blending_mode_code_linear_light, [](double under, double over) { return under + 2 * (over - 0.5); }},
            {blending_mode_code_linear_burn, [](double under, double over) { return under - (1 - over); }},
            {blending_mode_code_vivid_light, [](double under, double over) { return over < 0.5 ? burn(under, 2 * over) : dodge(under, 2 * over - 1); }},
            {blending_mode_code_pin_light, [](double under, double over) { return std::clamp(under, 2 * over - 1, 2 * over); }},
            {blending_mode_code_hard_mix, [](double under, double over) { return static_cast<double>(under >= 1 - over); }}}));
    constexpr NSUInteger intervals = 8;
    const auto ramp = [](NSUInteger step) static {
        const float level = static_cast<float>(step) / intervals;
        return std::array{level, 1 - level, 0.375F, 1.0F};
    };
    with_image(intervals + 1, intervals + 1, [&](const Image& image) {
        const auto backdrop = image.plane(image.extent.width, image.extent.height, [&](NSUInteger, NSUInteger y) { return ramp(y); });
        const auto source = image.plane(image.extent.width, image.extent.height, [&](NSUInteger x, NSUInteger) { return ramp(x); });
        image.each_pixel(composite(image, backdrop, source, mode), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto under = ramp(y);
            const auto over = ramp(x);
            const auto channel = [&](std::size_t component) { return evaluate(double(under[component]), double(over[component])); };
            CAPTURE(mode, under, over);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{channel(0), channel(1), channel(2), 1.0}, test::Tolerance{fp32_tolerance}));
        });
    });
}

TEST_CASE("A component blend takes hue, chroma and luminance from their designated layers", "[gpu][color]") {
    const auto [mode, hue, chroma, light] = GENERATE(table<Blending_mode_code, bool, bool, bool>(
        {{blending_mode_code_hue, true, false, false},
            {blending_mode_code_saturation, false, true, false},
            {blending_mode_code_color, true, true, false},
            {blending_mode_code_luminosity, false, false, true},
            {blending_mode_code_darker_color, false, false, false},
            {blending_mode_code_lighter_color, true, true, true}}));
    constexpr std::array backdrop{0.25F, 0.5F, 0.375F, 1.0F};
    constexpr std::array source{0.625F, 0.375F, 0.75F, 1.0F};
    const auto color = with_image(1, 1, [&](const Image& image) { return composite(image, image.solid(backdrop), image.solid(source), mode).front(); });
    const auto [low, high] = std::ranges::minmax(std::span{color}.first<3>());
    CAPTURE(mode, color);
    const float spread = chroma ? 0.375F : 0.25F;
    const std::array components{luminance(color), high - low, color[2] - color[1], color[0] - color[1], color[3]};
    const std::array expected{luminance(light ? source : backdrop), spread, hue ? spread : -spread / 2, hue ? 2 * spread / 3 : -spread, 1.0F};
    CHECK_THAT(components, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance}));
}

TEST_CASE("Clipping a color blend reaches the nearest gamut face without shifting hue or backdrop luminance", "[gpu][color]") {
    const auto level = GENERATE(0.125F, 0.875F);
    const auto rgb = with_image(1, 1, [&](const Image& image) { return composite(image, image.solid({level, level, level, 1}), image.solid({1, 0.25F, 0, 1}), blending_mode_code_color).front(); });
    CAPTURE(level, rgb);
    const bool dark = level < 0.5F;
    const std::array components{luminance(rgb), rgb[1] - rgb[2], dark ? rgb[2] : rgb[0], rgb[3]};
    const std::array expected{level, (rgb[0] - rgb[2]) / 4, dark ? 0.0F : 1.0F, 1.0F};
    CHECK_THAT(components, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance}));
}

TEST_CASE("Porter-Duff operators integrate the source-only, overlapping and destination-only regions", "[gpu][color]") {
    constexpr auto regions = std::to_array<std::tuple<Pixel_alpha_composition_mode_code, bool, bool, bool, bool>>(
        {{pixel_alpha_composition_mode_code_src_over, true, true, true, false},
            {pixel_alpha_composition_mode_code_src, true, true, false, false},
            {pixel_alpha_composition_mode_code_src_atop, false, true, true, false},
            {pixel_alpha_composition_mode_code_src_in, false, true, false, false},
            {pixel_alpha_composition_mode_code_src_out, true, false, false, false},
            {pixel_alpha_composition_mode_code_dest, false, false, true, true},
            {pixel_alpha_composition_mode_code_dest_atop, true, false, false, true},
            {pixel_alpha_composition_mode_code_dest_over, true, false, true, true},
            {pixel_alpha_composition_mode_code_dest_in, false, false, false, true},
            {pixel_alpha_composition_mode_code_dest_out, false, false, true, false},
            {pixel_alpha_composition_mode_code_clear, false, false, false, false},
            {pixel_alpha_composition_mode_code_xor, true, false, true, false},
            {pixel_alpha_composition_mode_code_plus, true, true, true, true}});
    static_assert(std::ranges::equal(regions | std::views::keys, magic_enum::enum_values<Pixel_alpha_composition_mode_code>() | std::views::take(regions.size())));
    const auto [mode, source_only, source_overlap, backdrop_only, backdrop_overlap] = GENERATE_COPY(from_range(regions));
    constexpr std::array source_color{0.75, 0.125, 0.5};
    constexpr std::array backdrop_color{0.25, 0.875, 0.375};
    constexpr std::array source_alpha{0.0, 0.375, 1.0};
    constexpr std::array backdrop_alpha{0.0, 0.625, 1.0};
    const auto premultiplied = [](const auto& rgb, double alpha) static { return std::array{float(rgb[0] * alpha), float(rgb[1] * alpha), float(rgb[2] * alpha), float(alpha)}; };
    with_image(backdrop_alpha.size(), source_alpha.size(), [&](const Image& image) {
        const auto backdrop = image.plane(image.extent.width, image.extent.height, [&](NSUInteger x, NSUInteger) { return premultiplied(backdrop_color, backdrop_alpha[x]); });
        const auto source = image.plane(image.extent.width, image.extent.height, [&](NSUInteger, NSUInteger y) { return premultiplied(source_color, source_alpha[y]); });
        image.each_pixel(composite(image, backdrop, source, blending_mode_code_normal, {.alpha = mode}), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            const double intersection = source_alpha[y] * backdrop_alpha[x];
            const double src = (source_only ? source_alpha[y] - intersection : 0.0) + (source_overlap ? intersection : 0.0);
            const double dst = (backdrop_only ? backdrop_alpha[x] - intersection : 0.0) + (backdrop_overlap ? intersection : 0.0);
            const auto channel = [&](std::size_t component) { return src * source_color[component] + dst * backdrop_color[component]; };
            CAPTURE(mode, source_alpha[y], backdrop_alpha[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{channel(0), channel(1), channel(2), std::min(1.0, src + dst)}, test::Tolerance{fp32_tolerance, fp32_tolerance}));
        });
    });
}

TEST_CASE("Partial opacity weights the source-only and overlapping regions of a multiply blend", "[gpu][color]") {
    const auto opacity = GENERATE(0.0F, 0.25F, 0.625F, 1.0F);
    constexpr std::array backdrop{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr std::array source{0.375F, 0.125F, 0.25F, 0.5F};
    CAPTURE(opacity, backdrop, source);
    const auto channel = [&](std::size_t component) { return std::lerp(backdrop[component], source[component] * (0.5F + backdrop[component]) + 0.5F * backdrop[component], opacity); };
    const std::array expected{channel(0), channel(1), channel(2), 0.5F + opacity / 4};
    const auto actual = with_image(1, 1, [&](const Image& image) { return composite(image, image.solid(backdrop), image.solid(source), blending_mode_code_multiply, {.opacity = opacity}).front(); });
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance, fp32_tolerance}));
}

TEST_CASE("Layers drawn at once match the same layers written to a texture between draws", "[gpu][color]") {
    with_image(2, 1, [&](const Image& image) {
        const auto ground = image.plane(std::array<std::array<float, 4>, 2>{{{0.5F, 2.0F, 0.25F, 1.0F}, {0.125F, 0.25F, 0.0625F, 0.5F}}}, 2);
        const auto stain = image.solid({0.125F, 0.25F, 0.375F, 0.5F}, 2);
        const auto glow = image.solid({4.0F, 0.5F, 0.25F, 0.0F}, 2);
        constexpr Layering faint{.opacity = 0.75F, .space = scene_light};
        const auto between = image.plane(composite(image, ground, stain, blending_mode_code_multiply, faint), 2);
        const auto apart = composite(image, between, glow, blending_mode_code_normal, faint);
        const std::array stack{ground_of(ground), layer_of(stain, blending_mode_code_multiply, faint), layer_of(glow, blending_mode_code_normal, faint)};
        CHECK(drawn(image, stack, {ground, stain, glow}) == apart);
    });
}

TEST_CASE("A layer smaller than its backdrop leaves the pixels beyond its edge unchanged, with and without a gel", "[gpu][color]") {
    const auto tinted = GENERATE(false, true);
    CAPTURE(tinted);
    constexpr std::array backdrop{0.5F, 0.25F, 2.0F, 1.0F};
    with_image(2, 2, [&](const Image& image) {
        const auto gel = tinted ? image.solid({0.5F, 0.5F, 0.5F, 1.0F}) : nil;
        const auto actual = composite(image, image.solid(backdrop, 2, 2), image.solid({0, 0, 0, 1}), blending_mode_code_multiply, {.space = scene_light, .transmission = gel});
        CHECK(actual.front() != backdrop);
        CHECK(std::ranges::all_of(actual | std::views::drop(1), [&](const auto& pixel) { return pixel == backdrop; }));
    });
}

TEST_CASE("Light without coverage adds over any backdrop and passes through every blending mode", "[gpu][color]") {
    const auto mode = GENERATE(blending_mode_code_normal, blending_mode_code_multiply, blending_mode_code_screen);
    constexpr std::array covered{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr std::array glow{0.75F, 16.0F, 0.25F, 0.0F};
    CAPTURE(mode);
    const auto actual = with_image(1, 1, [&](const Image& image) { return composite(image, image.solid(covered), image.solid(glow), mode, {.space = scene_light}); });
    CHECK(actual.front() == std::array{0.875F, 16.25F, 0.625F, 0.5F});
}

TEST_CASE("One matte masks forty titles, each drawn over its own frame alone", "[gpu][color]") {
    constexpr NSUInteger titles = 40;
    constexpr std::array page{0.5F, 0.25F, 0.125F, 1.0F};
    constexpr std::array ink{1.0F, 0.0F, 0.0F, 1.0F};
    with_image(2 * titles, 2, [&](const Image& image) {
        const auto ground = image.solid(page, image.extent.width, image.extent.height);
        const auto title = image.solid(ink, 1, 1);
        const auto held = [](NSUInteger x) static { return static_cast<float>(x / 2 % 3) / 2; };
        const auto matte = image.plane(image.extent.width, image.extent.height, [&](NSUInteger x, NSUInteger) { return std::array{held(x), 0.0F, 0.0F, 1.0F}; });
        std::vector<Layer_parameters> stack{ground_of(ground)};
        std::ranges::transform(std::views::indices(titles), std::back_inserter(stack), [&](NSUInteger at) {
            return pane(layer_of(title, blending_mode_code_normal, {.mask = matte}), {.rows = {{1, 0}, {0, 1}, {-0.5F - 2 * static_cast<float>(at), -0.5F}}});
        });
        image.each_pixel(drawn(image, stack, {ground, title, matte}), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            const float share = x % 2 == 0 && y == 0 ? held(x) : 0.0F;
            CHECK_THAT(
                pixel, Catch::Matchers::RangeEquals(std::array{std::lerp(page[0], ink[0], share), std::lerp(page[1], ink[1], share), std::lerp(page[2], ink[2], share), 1.0F}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("A title cropped from a sheet of titles takes in none of its neighbors at any size", "[gpu][color]") {
    const auto scale = GENERATE(0.4F, 1.0F, 3.0F);
    CAPTURE(scale);
    constexpr NSUInteger side = 16;
    with_image(side, side, [&](const Image& image) {
        const auto ground = image.solid({0, 0, 0, 1}, side, side);
        const auto sheet = image.plane(8, 4, [](NSUInteger x, NSUInteger) { return x < 4 ? std::array{1.0F, 0.0F, 0.0F, 1.0F} : std::array{0.0F, 1.0F, 0.0F, 1.0F}; });
        const float step = 1 / scale;
        auto title = pane(layer_of(sheet, blending_mode_code_normal), {.rows = {{step, 0}, {0, step}, {-step * side / 2, -step * side / 2}}});
        title.crop_middle = {0.25F, 0.5F};
        title.crop_size = {0.5F, 1};
        const auto pixels = drawn(image, std::array{ground_of(ground), title}, {ground, sheet});
        CHECK(std::ranges::all_of(pixels, [](const auto& pixel) static { return pixel[1] == 0; }));
        CHECK(std::ranges::any_of(pixels, [](const auto& pixel) static { return pixel[0] > 0.5F; }));
    });
}

TEST_CASE("A key on the canvas sees what the layers below laid, and a ramp on a title stays with the title", "[gpu][color]") {
    constexpr std::array dark{0.1F, 0.1F, 0.1F, 1.0F};
    constexpr std::array lamp{0.9F, 0.9F, 0.9F, 1.0F};
    constexpr std::array ink{1.0F, 0.0F, 0.0F, 1.0F};
    constexpr float open = INFINITY;
    const auto [chain, expected] = GENERATE(table<std::uint32_t, std::array<bool, 4>>({{1U, {false, true, false, false}}, {2U, {false, false, true, false}}}));
    CAPTURE(chain);
    @autoreleasepool {
        const test::metal::Operation_stage stage{4U, 1U};
        const auto ground = stage.plane([&](std::uint32_t, std::uint32_t) { return dark; });
        const auto glow = stage.plane([&](std::uint32_t x, std::uint32_t) { return x < 2U ? lamp : std::array<float, 4>{}; });
        const auto title = stage.plane({.width = 2U, .height = 1U}, [&](std::uint32_t, std::uint32_t) { return ink; });
        const auto lit = chained(picture_field(nil), window_key(1U, imaging_measure_light, 0.5F, open));
        const field_ramp across{
            .shape = field_ramp_shape_linear, .past = field_repeat_continued, .basis = field_basis_piece, .start = {}, .end = {.x = 1, .y = 0, .z = 0}, .clock = 0U, .begin = 0, .duration = 0
        };
        const auto right = chained(across, window_key(1U, imaging_measure_red, 0, open, 0, metal_pixel_alpha_opaque));
        const std::array<const void*, 2> chains{lit.data(), right.data()};
        std::array layers{layer_of(nil, blending_mode_code_normal), pane(layer_of(nil, blending_mode_code_normal), {.rows = {{1, 0}, {0, 1}, {-2, -0.5F}}})};
        layers.front().picture.handle = 1U;
        layers.back().picture.handle = 2U;
        layers.back().fields = chain;
        const imaging_layers stack{.layers = layers.data(), .layer_count = layers.size(), .fields = chains.data(), .field_count = chains.size(), .canvas = {}, .onto = 0U};
        const auto pixels =
            stage.picture(imaging_layers_plan, stack, imaging_layers_role_picture, {{imaging_layers_role_ground, ground}, {imaging_layers_role_laid, glow}, {imaging_layers_role_laid + 1U, title}});
        std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t x) {
            CAPTURE(x);
            CHECK_THAT(pixels[x], Catch::Matchers::RangeEquals(expected[x] ? ink : x < 2U ? lamp : dark, test::Tolerance{1e-6}));
        });
    }
}

TEST_CASE("Layers laid onto a picture keep what it held beside them, where a new picture starts clear", "[gpu][color]") {
    constexpr std::array page{0.5F, 0.25F, 0.125F, 1.0F};
    constexpr std::array ink{1.0F, 0.0F, 0.0F, 1.0F};
    const auto onto = GENERATE(0U, 1U);
    CAPTURE(onto);
    @autoreleasepool {
        const test::metal::Operation_stage stage{3U, 1U};
        const auto title = stage.plane({.width = 1U, .height = 1U}, [&](std::uint32_t, std::uint32_t) { return ink; });
        const auto finished = stage.plane([&](std::uint32_t, std::uint32_t) { return page; });
        auto layer = pane(layer_of(nil, blending_mode_code_normal), {.rows = {{1, 0}, {0, 1}, {-1.5F, -0.5F}}});
        layer.picture.handle = 1U;
        const imaging_layers stack{.layers = &layer, .layer_count = 1U, .fields = nullptr, .field_count = 0U, .canvas = {}, .onto = onto};
        stage.run(imaging_layers_plan, stack, {.role = imaging_layers_role_picture, .object = finished}, {{imaging_layers_role_laid, title}});
        std::array<std::array<float, 4>, 3> texels{};
        [finished getBytes:texels.data() bytesPerRow:sizeof(texels) fromRegion:MTLRegionMake2D(0U, 0U, texels.size(), 1U) mipmapLevel:0U];
        const auto beside = onto != 0U ? page : std::array<float, 4>{};
        CHECK(texels == std::array{beside, ink, beside});
    }
}

TEST_CASE("A pane of blue glass laid by its frame tints the letters under it and leaves the canvas beside it alone", "[gpu][color]") {
    constexpr std::array page{0.5F, 0.25F, 0.125F, 1.0F};
    constexpr std::array dye{0.25F, 0.5F, 1.0F, 1.0F};
    with_image(4, 1, [&](const Image& image) {
        const auto ground = image.solid(page, 4);
        const auto glass = image.solid({0, 0, 0, 1}, 2, 2);
        const auto gel = image.solid(dye, 2, 2);
        const auto laid = pane(layer_of(glass, blending_mode_code_normal, {.space = scene_light, .transmission = gel}), {.rows = {{1, 0}, {0, 1}, {-3, -0.5F}}});
        image.each_pixel(drawn(image, std::array{ground_of(ground), laid}, {ground, glass, gel}), [&](NSUInteger x, NSUInteger, const auto& pixel) {
            CAPTURE(x);
            const auto tint = [&](std::size_t channel) { return x < 2U ? page[channel] : page[channel] * dye[channel]; };
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{tint(0), tint(1), tint(2), 1.0F}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("Light added atop a backdrop scales with layer opacity alone and leaves the backdrop's coverage", "[gpu][color]") {
    const auto opacity = GENERATE(0.0F, 0.25F, 1.0F);
    CAPTURE(opacity);
    constexpr auto backdrop = std::to_array<std::array<float, 4>>({{0.5F, 0.25F, 0.125F, 0}, {0.5F, 0.25F, 0.125F, 0.5F}, {0.5F, 0.25F, 0.125F, 1}});
    constexpr auto source = std::to_array<std::array<float, 4>>({{0.25F, 4, 0.75F, 0.5F}, {0.25F, 4, 0.75F, 0}, {0.25F, 4, 0.75F, 1}});
    const auto lit = [opacity](const auto& under, const auto& over) { return std::array{under[0] + opacity * over[0], under[1] + opacity * over[1], under[2] + opacity * over[2], under[3]}; };
    with_image(source.size(), 1, [&](const Image& image) {
        const Layering light{.opacity = opacity, .alpha = pixel_alpha_composition_mode_code_light, .space = scene_light};
        const auto actual = composite(image, image.plane(backdrop, backdrop.size()), image.plane(source, source.size()), blending_mode_code_add, light);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::zip_transform(lit, backdrop, source)));
    });
}

TEST_CASE("Infinite color leaves every blend a number and vanishes at zero opacity", "[gpu][color]") {
    const auto mode = GENERATE(from_range(magic_enum::enum_values<Blending_mode_code>()));
    const auto alpha = GENERATE(pixel_alpha_composition_mode_code_src_over, pixel_alpha_composition_mode_code_light);
    CAPTURE(mode, alpha);
    constexpr std::array levels{0.0F, 0.18F, INFINITY};
    constexpr auto count = levels.size();
    with_image(count, count, [&](const Image& image) {
        const auto backdrop = image.plane(count, count, [&](NSUInteger, NSUInteger y) { return std::array{levels[y], levels[y], levels[y], 1.0F}; });
        const auto source = image.plane(count, count, [&](NSUInteger x, NSUInteger) { return std::array{levels[x], levels[x], levels[x], 1.0F}; });
        const auto at = [&](float opacity) { return composite(image, backdrop, source, mode, {.opacity = opacity, .alpha = alpha, .space = scene_light}); };
        CHECK(std::ranges::none_of(at(1), [](const auto& pixel) static { return std::isnan(pixel[0]); }));
        image.each_pixel(at(0), [&](NSUInteger, NSUInteger y, const auto& pixel) { CHECK(pixel == std::array{levels[y], levels[y], levels[y], 1.0F}); });
    });
}

TEST_CASE("Dissolve keeps whole colors and covers every aligned square by opacity times coverage to within one pixel", "[gpu][color]") {
    constexpr NSUInteger side = 32;
    constexpr NSUInteger block = 4;
    constexpr std::array backdrop{0.25F, 0.875F, 0.375F, 1.0F};
    constexpr std::array opaque{0.75F, 0.125F, 0.5F, 1.0F};
    const auto [opacity, alpha] = GENERATE(table<float, float>({{1, 0.25F}, {0.75F, 0.5F}, {0.6875F, 1}, {1, 1}, {0, 1}}));
    CAPTURE(opacity, alpha);
    const auto actual = with_image(side, side, [&](const Image& image) {
        return composite(
            image, image.solid(backdrop, side, side), image.solid({opaque[0] * alpha, opaque[1] * alpha, opaque[2] * alpha, alpha}, side, side), blending_mode_code_dissolve, {.opacity = opacity});
    });
    CHECK(std::ranges::all_of(actual, [&](const auto& pixel) { return pixel == backdrop || pixel == opaque; }));
    std::ranges::for_each(std::views::indices(side * side / (block * block)), [&](NSUInteger at) {
        const auto corner = (at / (side / block)) * block * side + (at % (side / block)) * block;
        const auto kept = std::ranges::count_if(std::views::indices(block * block), [&](NSUInteger cell) { return actual[corner + (cell / block) * side + cell % block] == opaque; });
        CHECK(std::abs(double(kept) - double(opacity) * double(alpha) * block * block) <= 1.0);
    });
}

TEST_CASE("Blends of unbounded light stay finite, positive and without steps across twenty stops", "[gpu][color]") {
    const auto mode = GENERATE(blending_mode_code_screen,
        blending_mode_code_overlay,
        blending_mode_code_hard_light,
        blending_mode_code_soft_light,
        blending_mode_code_color_dodge,
        blending_mode_code_color_burn,
        blending_mode_code_vivid_light);
    CAPTURE(mode);
    constexpr NSUInteger steps = 321;
    constexpr float per_stop = 16;
    const auto ramp = [](NSUInteger step) static {
        const float level = 0.18F * std::exp2((static_cast<float>(step) - 160) / per_stop);
        return std::array{level, level, level, 1.0F};
    };
    with_image(steps, steps, [&](const Image& image) {
        const auto backdrop = image.plane(steps, steps, [&](NSUInteger, NSUInteger y) { return ramp(y); });
        const auto source = image.plane(steps, steps, [&](NSUInteger x, NSUInteger) { return ramp(x); });
        const auto actual = composite(image, backdrop, source, mode, {.space = scene_light});
        CHECK(std::ranges::all_of(actual, [](const auto& pixel) static { return std::isfinite(pixel[0]) && pixel[0] >= 0; }));
        const auto smooth = [&](NSUInteger at, NSUInteger next, NSUInteger step) {
            const auto level = double(actual[at][0]);
            const auto rise = double(actual[next][0]) - level;
            return rise >= level * -1e-5 && rise <= level * (std::exp2(2.5 / double(per_stop)) - 1) + double(ramp(step + 1)[0]) - double(ramp(step)[0]);
        };
        CHECK(std::ranges::all_of(std::views::indices(steps * (steps - 1)), [&](NSUInteger at) { return smooth(at, at + steps, at / steps); }));
        CHECK(std::ranges::all_of(std::views::indices(steps * steps), [&](NSUInteger at) { return at % steps == steps - 1 || smooth(at, at + 1, at % steps); }));
    });
}

TEST_CASE("Stacks of light, of filters and of screens join in any grouping", "[gpu][color]") {
    const auto mode = GENERATE(blending_mode_code_normal, blending_mode_code_add, blending_mode_code_multiply, blending_mode_code_screen);
    const auto alpha = mode == blending_mode_code_normal ? 0.5F : 1.0F;
    CAPTURE(mode);
    constexpr std::array first{0.25F, 6.0F, 0.125F};
    constexpr std::array second{40.0F, 0.5F, 0.75F};
    constexpr std::array third{0.0625F, 2.0F, 300.0F};
    with_image(1, 1, [&](const Image& image) {
        const auto layer = [&](const std::array<float, 3>& rgb) { return image.solid({rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha}); };
        const auto joined = [&](id<MTLTexture> under, id<MTLTexture> over) { return composite(image, under, over, mode, {.space = scene_light}).front(); };
        const auto left = joined(image.solid(joined(layer(first), layer(second))), layer(third));
        const auto right = joined(layer(first), image.solid(joined(layer(second), layer(third))));
        CHECK_THAT(left, Catch::Matchers::RangeEquals(right, test::Tolerance{0, 4e-6}));
    });
}

TEST_CASE("Component blends of light take luminance from the working primaries at any exposure", "[gpu][color]") {
    const auto [mode, from_source] =
        GENERATE(table<Blending_mode_code, bool>({{blending_mode_code_hue, false}, {blending_mode_code_saturation, false}, {blending_mode_code_color, false}, {blending_mode_code_luminosity, true}}));
    const auto exposure = GENERATE(0.01F, 1.0F, 200.0F);
    CAPTURE(mode, exposure);
    const std::array backdrop{0.25F * exposure, 0.5F * exposure, 0.375F * exposure, 1.0F};
    const std::array source{6.0F, 0.375F, 0.75F, 1.0F};
    const auto level = [](const auto& rgb) static { return double(rec709.x) * double(rgb[0]) + double(rec709.y) * double(rgb[1]) + double(rec709.z) * double(rgb[2]); };
    const auto actual = with_image(1, 1, [&](const Image& image) { return composite(image, image.solid(backdrop), image.solid(source), mode, {.space = scene_light}).front(); });
    CHECK_THAT(level(actual), Catch::Matchers::WithinRel(level(from_source ? source : backdrop), 1e-5));
    CHECK(double(std::ranges::min(actual)) >= -1e-6 * level(actual));
}

TEST_CASE("A gel tints what is behind it, two gels multiply and neither lowers the light of a glow", "[gpu][color]") {
    constexpr std::array backdrop{2.0F, 8.0F, 0.5F, 1.0F};
    constexpr std::array gel{0.75F, 0.5F, 0.25F, 0.0F};
    constexpr std::array glow{0.5F, 0.25F, 4.0F, 0.0F};
    with_image(1, 1, [&](const Image& image) {
        const Layering tinted{.space = scene_light, .transmission = image.solid(gel)};
        const auto through = [&](id<MTLTexture> under, const std::array<float, 4>& emission) { return composite(image, under, image.solid(emission), blending_mode_code_normal, tinted).front(); };
        const auto once = through(image.solid(backdrop), glow);
        CHECK_THAT(once, Catch::Matchers::RangeEquals(std::array{2.0F, 4.25F, 4.125F, 1.0F}, test::Tolerance{fp32_tolerance}));
        CHECK_THAT(through(image.solid(once), {}), Catch::Matchers::RangeEquals(std::array{1.5F, 2.125F, 1.03125F, 1.0F}, test::Tolerance{fp32_tolerance}));
    });
}

TEST_CASE("Every blending space returns a layer it leaves unchanged and scales with its reference white", "[gpu][color]") {
    const auto space = GENERATE(blending_space_code_scene_linear, blending_space_code_logarithmic, blending_space_code_display);
    const auto mode = GENERATE(blending_mode_code_lighten, blending_mode_code_screen, blending_mode_code_overlay);
    CAPTURE(space, mode);
    constexpr std::array under{0.02F, 0.18F, 0.75F, 1.0F};
    constexpr std::array over{0.01F, 0.4F, 0.3F, 1.0F};
    constexpr float nits = 203;
    with_image(1, 1, [&](const Image& image) {
        const auto joined = [&](float white, const std::array<float, 4>& source, Blending_mode_code applied) {
            const Blending_parameters stated{.mode = applied, .space = space, .white = white, .grey = 0.18F, .latitude = 10, .luminance = rec709};
            const auto scaled = [&](const std::array<float, 4>& color) { return image.solid({color[0] * white, color[1] * white, color[2] * white, 1}); };
            const auto [red, green, blue, alpha] = composite(image, scaled(under), scaled(source), applied, {.space = stated}).front();
            return std::array{red / white, green / white, blue / white, alpha};
        };
        CHECK_THAT(joined(nits, over, mode), Catch::Matchers::RangeEquals(joined(1, over, mode), test::Tolerance{1e-6, 2e-5}));
        CHECK_THAT(joined(1, {0, 0, 0, 1}, blending_mode_code_screen), Catch::Matchers::RangeEquals(under, test::Tolerance{1e-6, 2e-5}));
    });
}

TEST_CASE("Modes pivoting on grey keep their result when grey and both lights share an exposure", "[gpu][color]") {
    const auto mode = GENERATE(blending_mode_code_overlay, blending_mode_code_hard_light, blending_mode_code_exclusion, blending_mode_code_linear_light, blending_mode_code_pin_light);
    const auto exposure = GENERATE(0.0625F, 64.0F);
    CAPTURE(mode, exposure);
    constexpr std::array under{0.03F, 0.5F, 9.0F, 1.0F};
    with_image(1, 1, [&](const Image& image) {
        const auto joined = [&](float gain, const std::array<float, 4>& over) {
            Blending_parameters stated = scene_light;
            stated.grey *= gain;
            const auto scaled = [&](const std::array<float, 4>& color) { return image.solid({color[0] * gain, color[1] * gain, color[2] * gain, 1}); };
            const auto [red, green, blue, alpha] = composite(image, scaled(under), scaled(over), mode, {.space = stated}).front();
            return std::array{red / gain, green / gain, blue / gain, alpha};
        };
        std::ranges::for_each(std::to_array<std::array<float, 4>>({{0.02F, 0.1F, 0.17F, 1}, {0.2F, 3, 40, 1}}), [&](const auto& over) {
            CAPTURE(over);
            CHECK_THAT(joined(exposure, over), Catch::Matchers::RangeEquals(joined(1, over), test::Tolerance{1e-6, 1e-5}));
        });
    });
}

TEST_CASE("Screened light stays between its brighter input and the sum, excluded light between the soft difference and the sum", "[gpu][color]") {
    const auto [mode, least] = GENERATE(table<Blending_mode_code, double (*)(double, double)>(
        {{blending_mode_code_screen, [](double under, double over) { return std::max(under, over); }},
            {blending_mode_code_exclusion, [](double under, double over) { return under + over > 0 ? (under - over) * (under - over) / (under + over) : 0.0; }}}));
    CAPTURE(mode);
    constexpr auto levels = std::to_array<std::array<float, 4>>({{0, 0.05F, 0.18F, 1}, {1, 2, 400, 1}, {5000, 0.5F, 30, 1}});
    constexpr auto count = levels.size();
    with_image(count, count, [&](const Image& image) {
        const auto backdrop = image.plane(count, count, [&](NSUInteger, NSUInteger y) { return levels[y]; });
        const auto source = image.plane(count, count, [&](NSUInteger x, NSUInteger) { return levels[x]; });
        image.each_pixel(composite(image, backdrop, source, mode, {.space = scene_light}), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                const auto under = double(levels[y][channel]);
                const auto over = double(levels[x][channel]);
                CAPTURE(under, over);
                CHECK(double(pixel[channel]) >= least(under, over) * (1 - 1e-5) - 1e-6);
                CHECK(double(pixel[channel]) <= (under + over) * (1 + 1e-5));
            });
        });
    });
}

}
}
