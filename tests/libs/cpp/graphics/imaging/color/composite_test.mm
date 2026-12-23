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
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/color/composite.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double fp32_tolerance = 2e-6;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto luminance = [](const auto& rgb) static { return 0.3F * rgb[0] + 0.59F * rgb[1] + 0.11F * rgb[2]; };

auto composite(const Image& image,
    id<MTLTexture> _Nonnull backdrop,
    id<MTLTexture> _Nonnull source,
    Blending_mode_code mode,
    float opacity = 1,
    Pixel_alpha_composition_mode_code alpha = pixel_alpha_composition_mode_code_src_over,
    std::span<const Instruction<Mask_parameters>> masks = {},
    std::vector<id<MTLAllocation>> reads = {}) -> std::vector<std::array<float, 4>> {
    const Composited_parameters layer{.mode = mode, .opacity = opacity, .alpha = alpha, .masks = static_cast<std::uint32_t>(masks.size())};
    const auto payload = std::views::concat(std::as_bytes(std::span{&layer, 1UZ}), std::as_bytes(masks));
    const auto settings = masks.empty() ? image.uniform(layer) : checked(image.gpu.upload(payload | std::ranges::to<std::vector>()));
    return image.pass("composited", {backdrop, source}, {settings, image.uniform(metal_grid_origin{})}, std::move(reads));
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto matte_row(const Image& image, std::span<const std::array<float, 4>> samples) -> id<MTLTexture> _Nonnull {
    const auto half = [&] {
        const auto pixels = samples
                            | std::views::transform([](const auto& sample) static { return std::apply([](auto... channel) static { return std::array{static_cast<_Float16>(channel)...}; }, sample); })
                            | std::ranges::to<std::vector>();
        return checked(image.gpu.texture(MTLSizeMake(samples.size(), 1U, 1U), MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{pixels})));
    };
    return image.gpu.device().supports32BitFloatFiltering ? image.plane(samples, samples.size()) : half();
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
    static_assert(std::ranges::equal(regions | std::views::keys, magic_enum::enum_values<Pixel_alpha_composition_mode_code>()));
    const auto [mode, source_only, source_overlap, backdrop_only, backdrop_overlap] = GENERATE_COPY(from_range(regions));
    constexpr std::array source_color{0.75, 0.125, 0.5};
    constexpr std::array backdrop_color{0.25, 0.875, 0.375};
    constexpr std::array source_alpha{0.0, 0.375, 1.0};
    constexpr std::array backdrop_alpha{0.0, 0.625, 1.0};
    const auto premultiplied = [](const auto& rgb, double alpha) static { return std::array{float(rgb[0] * alpha), float(rgb[1] * alpha), float(rgb[2] * alpha), float(alpha)}; };
    with_image(backdrop_alpha.size(), source_alpha.size(), [&](const Image& image) {
        const auto backdrop = image.plane(image.extent.width, image.extent.height, [&](NSUInteger x, NSUInteger) { return premultiplied(backdrop_color, backdrop_alpha[x]); });
        const auto source = image.plane(image.extent.width, image.extent.height, [&](NSUInteger, NSUInteger y) { return premultiplied(source_color, source_alpha[y]); });
        image.each_pixel(composite(image, backdrop, source, blending_mode_code_normal, 1, mode), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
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
    const auto actual = with_image(1, 1, [&](const Image& image) { return composite(image, image.solid(backdrop), image.solid(source), blending_mode_code_multiply, opacity).front(); });
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance, fp32_tolerance}));
}

TEST_CASE("A dispatch origin leaves the preceding pixels untouched even when the layer clears the destination", "[gpu][color]") {
    const auto start = GENERATE(1U, 31U, 32U, 33U);
    CAPTURE(start);
    constexpr auto width = 34U;
    constexpr std::array sentinel{-9999.0F, -9999.0F, -9999.0F, -9999.0F};
    constexpr Composited_parameters clear{.mode = blending_mode_code_normal, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_clear, .masks = 0};
    with_image(width, 1, [&](const Image& image) {
        const std::vector initialized(width, sentinel);
        const auto output = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{initialized})));
        const std::array steps{Step{test::metal::Dispatch{
            .entry = "composited",
            .grid = MTLSizeMake(width - start, 1, 1),
            .buffers = {{.buffer = image.uniform(clear)}, {.index = 1, .buffer = image.uniform(metal_grid_origin{.x = start, .y = 0})}},
            .textures = {{.texture = output}, {.index = 1, .texture = image.solid({0, 0.25F, 0, 0.25F}, width)}, {.index = 2, .texture = image.solid({0.5F, 0, 0, 0.5F}, width)}}
        }}};
        const auto actual = image.read(output, steps);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::concat(std::views::repeat(sentinel, start), std::views::repeat(std::array<float, 4>{}, width - start))));
    });
}

TEST_CASE("Hidden RGB in either transparent layer contributes no light to source-over", "[gpu][color]") {
    const auto mode = GENERATE(blending_mode_code_normal, blending_mode_code_multiply);
    constexpr std::array visible{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr std::array hidden{0.75F, 0.125F, 0.25F, 0.0F};
    CAPTURE(mode);
    with_image(2, 1, [&](const Image& image) {
        const auto actual = composite(image, image.plane(std::array{visible, hidden}, 2), image.plane(std::array{hidden, visible}, 2), mode);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::repeat(visible, image.extent.width)));
    });
}

TEST_CASE("The order of subtraction and intersection determines how much an inverted matte removes", "[gpu][color]") {
    const auto subtract_first = GENERATE(false, true);
    constexpr std::array removed{0.0F, 0.125F, 0.375F, 0.5F};
    const auto mask = [](Mask_operation_code operation, metal_table_texture matte = {}, std::uint32_t inverted = 0) static {
        return Instruction<Mask_parameters>{.parameters = {.matte = matte, .operation = operation, .inverted = inverted, .key = mask_key_code_alpha, .levels = {}, .luminance = {}}};
    };
    with_image(removed.size(), 1, [&](const Image& image) {
        const auto matte = matte_row(image, std::to_array<std::array<float, 4>>({{0, 0, 0, 1}, {0, 0, 0, 0.5F}}));
        const auto add = mask(mask_operation_code_add);
        const auto intersect = mask(mask_operation_code_multiply);
        const auto subtract = mask(mask_operation_code_subtract, std::bit_cast<metal_table_texture>(matte.gpuResourceID), 1);
        const auto masks = subtract_first ? std::array{add, subtract, intersect} : std::array{add, intersect, subtract};
        const auto backdrop = image.solid({0, 0, 0.5F, 0.5F}, removed.size());
        const auto source = image.solid({1, 0, 0, 1}, removed.size());
        const auto actual = composite(image, backdrop, source, blending_mode_code_normal, 1, pixel_alpha_composition_mode_code_src, masks, {matte});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& pixel) {
            const float alpha = std::max(0.0F, 0.25F - removed[x] * (subtract_first ? 0.5F : 1.0F));
            CAPTURE(subtract_first, x);
            CHECK(pixel == std::array{alpha, 0.0F, 0.0F, alpha});
        });
    });
}

TEST_CASE("Each mask key weighs its matte's light, or the backdrop's without a matte, and an inverted mask keeps the rest", "[gpu][color]") {
    const auto [key, levels, stored, weight] = GENERATE(table<Mask_key_code, std::array<float, 2>, std::array<float, 4>, float>(
        {{mask_key_code_lightness, {}, {0.5F, 0.25F, 0.125F, 0.5F}, 0.25F},
            {mask_key_code_lightness, {}, {0.5F, 0.5F, 1, 1}, 0.75F},
            {mask_key_code_lightness, {}, {1, 1, 1, 0}, 0},
            {mask_key_code_luminance, {0.5F, 1}, {0.5F, 0.5F, 0.5F, 1}, 1},
            {mask_key_code_luminance, {0.25F, 0.5F}, {0.5F, 0.5F, 0.5F, 1}, 1},
            {mask_key_code_luminance, {0.5625F, 1}, {0.5F, 0.5F, 0.5F, 1}, 0},
            {mask_key_code_luminance, {0.375F, 0.625F}, {0.25F, 0.25F, 0.25F, 0.5F}, 1},
            {mask_key_code_luminance, {0, 1}, {0.5F, 0.5F, 0.5F, 0}, 0},
            {mask_key_code_clipping, {0.125F, 0.875F}, {0.125F, 0.5F, 0.75F, 1}, 0},
            {mask_key_code_clipping, {0.125F, 0.875F}, {0.5F, 0.5F, 0.875F, 1}, 1},
            {mask_key_code_clipping, {0.125F, 0.875F}, {0.5F, 0.0625F, 0.5F, 1}, 1},
            {mask_key_code_clipping, {0.125F, 0.875F}, {0.25F, 0.25F, 0.46875F, 0.5F}, 1},
            {mask_key_code_clipping, {0.125F, 0.875F}, {1, 1, 1, 0}, 0}}));
    const auto inverted = GENERATE(0U, 1U);
    const auto attached = GENERATE(false, true);
    CAPTURE(key, levels, stored, inverted, attached);
    with_image(1, 1, [&](const Image& image) {
        const auto matte = matte_row(image, std::views::single(stored));
        const Mask_parameters mask{
            .matte = attached ? std::bit_cast<metal_table_texture>(matte.gpuResourceID) : metal_table_texture{},
            .operation = mask_operation_code_add,
            .inverted = inverted,
            .key = key,
            .levels = {levels[0], levels[1]},
            .luminance = {.x = 0.25F, .y = 0.25F, .z = 0.5F}
        };
        const auto reads = attached ? std::vector<id<MTLAllocation>>{matte} : std::vector<id<MTLAllocation>>{};
        const auto actual = composite(image,
            attached ? image.solid({}) : matte,
            image.solid({1, 0, 0, 1}),
            blending_mode_code_normal,
            1,
            pixel_alpha_composition_mode_code_src,
            std::array{Instruction<Mask_parameters>{.parameters = mask}},
            reads);
        const float kept = inverted != 0U ? 1 - weight : weight;
        CHECK(actual.front() == std::array{kept, 0.0F, 0.0F, kept});
    });
}

TEST_CASE("Light added atop a backdrop scales with layer opacity alone and leaves the backdrop's coverage", "[gpu][color]") {
    const auto opacity = GENERATE(0.0F, 0.25F, 1.0F);
    CAPTURE(opacity);
    constexpr auto backdrop = std::to_array<std::array<float, 4>>({{0.5F, 0.25F, 0.125F, 0}, {0.5F, 0.25F, 0.125F, 0.5F}, {0.5F, 0.25F, 0.125F, 1}});
    constexpr auto source = std::to_array<std::array<float, 4>>({{0.25F, 4, 0.75F, 0.5F}, {0.25F, 4, 0.75F, 0}, {0.25F, 4, 0.75F, 1}});
    const auto lit = [opacity](const auto& under, const auto& over) { return std::array{under[0] + opacity * over[0], under[1] + opacity * over[1], under[2] + opacity * over[2], under[3]}; };
    with_image(source.size(), 1, [&](const Image& image) {
        const auto actual = composite(image, image.plane(backdrop, backdrop.size()), image.plane(source, source.size()), blending_mode_code_add, opacity, pixel_alpha_composition_mode_code_src_atop);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::zip_transform(lit, backdrop, source)));
    });
}

TEST_CASE("Dissolve chooses whole colors at the joint probability of layer opacity and coverage", "[gpu][color]") {
    const auto opacity = GENERATE(0.25F, 0.75F, 1.0F);
    const auto alpha = GENERATE(0.5F, 1.0F);
    constexpr std::array backdrop{0.25F, 0.875F, 0.375F, 1.0F};
    constexpr std::array opaque{0.75F, 0.125F, 0.5F, 1.0F};
    const std::array source{opaque[0] * alpha, opaque[1] * alpha, opaque[2] * alpha, alpha};
    constexpr NSUInteger samples = 4096;
    const auto actual =
        with_image(samples, 1, [&](const Image& image) { return composite(image, image.solid(backdrop, samples), image.solid(source, samples), blending_mode_code_dissolve, opacity); });
    const auto probability = double(alpha) * double(opacity);
    const double deviation = std::sqrt(samples * probability * (1 - probability));
    CAPTURE(opacity, alpha);
    CHECK(std::ranges::all_of(actual, [&](const auto& value) { return value == backdrop || value == opaque; }));
    CHECK_THAT(double(std::ranges::count(actual, opaque)), Catch::Matchers::WithinAbs(samples * probability, 6 * deviation));
}

}
}
