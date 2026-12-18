#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/composite.h"
}

using test::metal::Buffer_binding;
using test::metal::checked;
using test::metal::Texture_binding;

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double fp32_tolerance = 2e-6;
constexpr float unwritten = -9999.0F;
constexpr std::array<float, 4> sentinel{unwritten, unwritten, unwritten, unwritten};

// --- [MODELS] --------------------------------------------------------------------------

struct Masked_layer {
    Composited_parameters composition;
    std::array<imaging::Instruction<Mask_parameters>, 3> masks;
};

static_assert(offsetof(Masked_layer, masks) == sizeof(Composited_parameters));

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto composite = [](std::span<const std::array<float, 4>> backdrop,
                               std::span<const std::array<float, 4>> source,
                               Composited_parameters parameters,
                               metal_grid_origin origin = {}) static -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        REQUIRE(backdrop.size() == source.size());
        REQUIRE(origin.x < source.size());
        REQUIRE(origin.y == 0U);
        const imaging::Image image{.extent = MTLSizeMake(source.size(), 1, 1)};
        const auto& harness = image.gpu;
        const std::vector initialized(source.size(), sentinel);
        const auto output = checked(harness.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{initialized})));
        const std::array textures{
            Texture_binding{.index = 0, .texture = output},
            Texture_binding{.index = 1, .texture = image.plane(backdrop, backdrop.size())},
            Texture_binding{.index = 2, .texture = image.plane(source, source.size())}
        };
        const std::array bindings{
            Buffer_binding{.index = 0, .buffer = checked(harness.upload(std::array{parameters}))}, Buffer_binding{.index = 1, .buffer = checked(harness.upload(std::array{origin}))}
        };
        checked(harness.dispatch("composited", MTLSizeMake(source.size() - origin.x, 1, 1), bindings, {}, textures));
        return checked(harness.read_texture<std::array<float, 4>>(output));
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Separable blends follow their channel laws on both sides of half intensity", "[gpu][color]") {
    const auto [mode, evaluate] = GENERATE(table<Blending_mode_code, double (*)(double, double)>(
        {{blending_mode_code_multiply, [](double backdrop, double source) { return backdrop * source; }},
            {blending_mode_code_screen, [](double backdrop, double source) { return 1 - (1 - backdrop) * (1 - source); }},
            {blending_mode_code_overlay, [](double backdrop, double source) { return backdrop + (2 * source - 1) * std::min(backdrop, 1 - backdrop); }},
            {blending_mode_code_hard_light, [](double backdrop, double source) { return source + (2 * backdrop - 1) * std::min(source, 1 - source); }},
            {blending_mode_code_soft_light,
                [](double backdrop, double source) {
                    const auto x = backdrop - 0.25;
                    const auto lifted = x < 0 ? 0.5 + x + 16 * x * x * x : std::sqrt(backdrop);
                    return source < 0.5 ? std::lerp(backdrop * backdrop, backdrop, 2 * source) : std::lerp(backdrop, lifted, 2 * source - 1);
                }},
            {blending_mode_code_darken, [](double backdrop, double source) { return std::min(backdrop, source); }},
            {blending_mode_code_lighten, [](double backdrop, double source) { return std::max(backdrop, source); }},
            {blending_mode_code_color_dodge, [](double backdrop, double source) { return backdrop <= 0            ? 0.0
                                                                                         : backdrop + source >= 1 ? 1.0
                                                                                                                  : backdrop / (1 - source); }},
            {blending_mode_code_color_burn, [](double backdrop, double source) { return backdrop >= 1            ? 1.0
                                                                                        : backdrop + source <= 1 ? 0.0
                                                                                                                 : (backdrop + source - 1) / source; }},
            {blending_mode_code_difference, [](double backdrop, double source) { return std::abs(source - backdrop); }},
            {blending_mode_code_exclusion, [](double backdrop, double source) { return std::lerp(backdrop, 1 - backdrop, source); }},
            {blending_mode_code_add, [](double backdrop, double source) { return backdrop + source; }},
            {blending_mode_code_subtract, [](double backdrop, double source) { return backdrop - source; }},
            {blending_mode_code_divide, [](double backdrop, double source) { return source > 0 ? backdrop / source : backdrop; }},
            {blending_mode_code_linear_light, [](double backdrop, double source) { return backdrop + 2 * (source - 0.5); }},
            {blending_mode_code_linear_burn, [](double backdrop, double source) { return backdrop - (1 - source); }},
            {blending_mode_code_vivid_light,
                [](double backdrop, double source) {
                    return source <= 0   ? static_cast<double>(backdrop >= 1)
                           : source >= 1 ? static_cast<double>(backdrop > 0)
                                         : std::clamp(source < 0.5 ? (backdrop + 2 * source - 1) / (2 * source) : backdrop / (2 - 2 * source), 0.0, 1.0);
                }},
            {blending_mode_code_pin_light, [](double backdrop, double source) { return std::clamp(backdrop, 2 * source - 1, 2 * source); }},
            {blending_mode_code_hard_mix, [](double backdrop, double source) { return static_cast<double>(backdrop >= 1 - source); }}}));
    const auto ramp = [](int step) { return std::array{static_cast<float>(step) / 8, 1 - static_cast<float>(step) / 8, 0.375F, 1.0F}; };
    const auto backdrop = std::views::indices(81) | std::views::transform([&](int pixel) { return ramp(pixel / 9); }) | std::ranges::to<std::vector>();
    const auto source = std::views::indices(81) | std::views::transform([&](int pixel) { return ramp(pixel % 9); }) | std::ranges::to<std::vector>();
    const auto actual = composite(backdrop, source, {.mode = mode, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0});
    std::ranges::for_each(std::views::indices(source.size()), [&](std::size_t pixel) {
        const auto channel = [&](std::size_t component) { return evaluate(static_cast<double>(backdrop[pixel][component]), static_cast<double>(source[pixel][component])); };
        CAPTURE(mode, backdrop[pixel], source[pixel]);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(std::array{channel(0), channel(1), channel(2), 1.0}, test::Tolerance{fp32_tolerance}));
    });
}

TEST_CASE("A component blend takes hue, chroma and luminance from their designated layers", "[gpu][color]") {
    const auto [mode, hue, chroma, light] = GENERATE(table<Blending_mode_code, int, int, int>(
        {{blending_mode_code_hue, 1, 0, 0},
            {blending_mode_code_saturation, 0, 1, 0},
            {blending_mode_code_color, 1, 1, 0},
            {blending_mode_code_luminosity, 0, 0, 1},
            {blending_mode_code_darker_color, 0, 0, 0},
            {blending_mode_code_lighter_color, 1, 1, 1}}));
    constexpr std::array backdrop{0.25F, 0.5F, 0.375F, 1.0F};
    constexpr std::array source{0.625F, 0.375F, 0.75F, 1.0F};
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0});
    const auto& color = actual.front();
    const float spread = *std::ranges::max_element(std::span{color}.first<3>()) - *std::ranges::min_element(std::span{color}.first<3>());
    const auto level = [](const auto& rgb) { return 0.3F * rgb[0] + 0.59F * rgb[1] + 0.11F * rgb[2]; };
    CAPTURE(mode, color);
    const std::array components{level(color), spread, color[2] - color[1], color[0] - color[1]};
    const std::array expected{level(light != 0 ? source : backdrop), chroma != 0 ? 0.375F : 0.25F, hue != 0 ? spread : -spread / 2, hue != 0 ? 2 * spread / 3 : -spread};
    CHECK_THAT(components, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance}));
}

TEST_CASE("Clipping a color blend reaches the nearest gamut face without shifting hue or backdrop luminance", "[gpu][color]") {
    const auto level = GENERATE(0.125F, 0.875F);
    const std::array backdrop{level, level, level, 1.0F};
    constexpr std::array source{1.0F, 0.25F, 0.0F, 1.0F};
    const auto rgb =
        composite(std::views::single(backdrop), std::views::single(source), {.mode = blending_mode_code_color, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0}).front();
    CAPTURE(level, rgb);
    const bool dark = level < 0.5F;
    const std::array components{0.3F * rgb[0] + 0.59F * rgb[1] + 0.11F * rgb[2], rgb[1] - rgb[2], dark ? rgb[2] : rgb[0]};
    const std::array expected{level, (rgb[0] - rgb[2]) / 4, dark ? 0.0F : 1.0F};
    CHECK_THAT(components, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance}));
}

TEST_CASE("Porter-Duff operators integrate the source-only, overlapping and destination-only regions", "[gpu][color]") {
    constexpr std::array source_color{0.75, 0.125, 0.5};
    constexpr std::array backdrop_color{0.25, 0.875, 0.375};
    constexpr std::array<std::tuple<Pixel_alpha_composition_mode_code, bool, bool, bool, bool>, magic_enum::enum_count<Pixel_alpha_composition_mode_code>()> rows{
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
            {pixel_alpha_composition_mode_code_plus, true, true, true, true}}
    };
    static_assert(std::ranges::equal(rows | std::views::transform([](const auto& row) { return std::get<0>(row); }), magic_enum::enum_values<Pixel_alpha_composition_mode_code>()));
    const auto [mode, source_only, source_overlap, backdrop_only, backdrop_overlap] = GENERATE_COPY(from_range(rows));
    constexpr std::array source_alpha{0.0, 0.375, 1.0};
    constexpr std::array backdrop_alpha{0.0, 0.625, 1.0};
    const auto alphas = std::views::indices(source_alpha.size() * backdrop_alpha.size())
                        | std::views::transform([&](std::size_t index) { return std::array{source_alpha[index / backdrop_alpha.size()], backdrop_alpha[index % backdrop_alpha.size()]}; });
    const auto premultiplied = [](const auto& colors, double alpha) {
        return std::array{static_cast<float>(colors[0] * alpha), static_cast<float>(colors[1] * alpha), static_cast<float>(colors[2] * alpha), static_cast<float>(alpha)};
    };
    const auto source = alphas | std::views::transform([&](const auto& pair) { return premultiplied(source_color, std::get<0>(pair)); }) | std::ranges::to<std::vector>();
    const auto backdrop = alphas | std::views::transform([&](const auto& pair) { return premultiplied(backdrop_color, std::get<1>(pair)); }) | std::ranges::to<std::vector>();
    const auto result = composite(backdrop, source, {.mode = blending_mode_code_normal, .opacity = 1.0F, .alpha = mode, .masks = 0U});
    REQUIRE(result.size() == alphas.size());
    std::ranges::for_each(std::views::zip(alphas, result), [&, mode](const auto& row) {
        const auto& [alpha, actual] = row;
        const auto [src_alpha, dst_alpha] = alpha;
        const double intersection = src_alpha * dst_alpha;
        const double src = (source_only ? src_alpha - intersection : 0.0) + (source_overlap ? intersection : 0.0);
        const double dst = (backdrop_only ? dst_alpha - intersection : 0.0) + (backdrop_overlap ? intersection : 0.0);
        const std::array<double, 4> expected{
            (src * source_color[0]) + (dst * backdrop_color[0]), (src * source_color[1]) + (dst * backdrop_color[1]), (src * source_color[2]) + (dst * backdrop_color[2]), std::min(1.0, src + dst)
        };
        CAPTURE(mode, src_alpha, dst_alpha);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance, fp32_tolerance}));
    });
}

TEST_CASE("Partial opacity weights the source-only and overlapping regions of a multiply blend", "[gpu][color]") {
    const auto opacity = GENERATE(0.0F, 0.25F, 0.625F, 1.0F);
    constexpr std::array<float, 4> backdrop{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr std::array<float, 4> source{0.375F, 0.125F, 0.25F, 0.5F};
    CAPTURE(opacity, backdrop, source);
    const auto channel = [&](std::size_t component) { return std::lerp(backdrop[component], source[component] * (0.5F + backdrop[component]) + 0.5F * backdrop[component], opacity); };
    const std::array expected{channel(0), channel(1), channel(2), 0.5F + opacity / 4};
    const auto actual = composite(
        std::views::single(backdrop), std::views::single(source), {.mode = blending_mode_code_multiply, .opacity = opacity, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), Catch::Matchers::RangeEquals(expected, test::Tolerance{fp32_tolerance, fp32_tolerance}));
}

TEST_CASE("A dispatch origin leaves the preceding pixels untouched even when the layer clears the destination", "[gpu][color]") {
    const auto start = GENERATE(1U, 31U, 32U, 33U);
    const std::vector backdrop(34, std::array{0.0F, 0.25F, 0.0F, 0.25F});
    const std::vector source(34, std::array{0.5F, 0.0F, 0.0F, 0.5F});
    const auto actual = composite(backdrop, source, {.mode = blending_mode_code_normal, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_clear, .masks = 0}, {.x = start, .y = 0});
    CAPTURE(start);
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::concat(std::views::repeat(sentinel, start), std::views::repeat(std::array<float, 4>{}, 34U - start))));
}

TEST_CASE("Hidden RGB in either transparent layer contributes no light to source-over", "[gpu][color]") {
    const auto mode = GENERATE(blending_mode_code_normal, blending_mode_code_multiply);
    constexpr std::array visible{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr std::array hidden{0.75F, 0.125F, 0.25F, 0.0F};
    const auto actual = composite(std::array{visible, hidden}, std::array{hidden, visible}, {.mode = mode, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0});
    CAPTURE(mode);
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::repeat(visible, 2)));
}

TEST_CASE("The order of subtraction and intersection determines how much an inverted matte removes", "[gpu][color]") {
    const auto subtract_first = GENERATE(false, true);
    const imaging::Image image{.extent = MTLSizeMake(4, 1, 1)};
    const auto matte = image.plane(std::array{std::array{0.0F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 0.5F}}, 2);
    const auto mask = [](Mask_operation_code op, std::uint64_t texture, std::uint32_t invert) {
        return imaging::Instruction<Mask_parameters>{
            .header = {.stride = sizeof(imaging::Instruction<Mask_parameters>), .reserved = {}},
            .parameters = {.matte = {texture}, .operation = op, .inverted = invert, .key = mask_key_code_alpha, .levels = {}, .luminance = {}}
        };
    };
    const auto add = mask(mask_operation_code_add, 0, 0);
    const auto subtract = mask(mask_operation_code_subtract, matte.gpuResourceID._impl, 1);
    const auto intersect = mask(mask_operation_code_multiply, 0, 0);
    const Masked_layer layer{
        .composition = {.mode = blending_mode_code_normal, .opacity = 1, .alpha = pixel_alpha_composition_mode_code_src, .masks = 3},
        .masks = subtract_first ? std::array{add, subtract, intersect} : std::array{add, intersect, subtract}
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "composited",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{layer}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures =
                {{.index = 1, .texture = image.plane(std::vector(4, std::array{0.0F, 0.0F, 0.5F, 0.5F}), 4)},
                    {.index = 2, .texture = image.plane(std::vector(4, std::array{1.0F, 0.0F, 0.0F, 1.0F}), 4)}},
            .indirect_resources = {matte}});
    constexpr std::array removed{0.0F, 0.125F, 0.375F, 0.5F};
    std::ranges::for_each(std::views::indices(removed.size()), [&](std::size_t pixel) {
        const float alpha = std::max(0.0F, 0.25F - removed[pixel] * (subtract_first ? 0.5F : 1.0F));
        CAPTURE(subtract_first, pixel);
        CHECK(actual[pixel] == std::array{alpha, 0.0F, 0.0F, alpha});
    });
}

TEST_CASE("Dissolve chooses whole colors at the joint probability of layer opacity and coverage", "[gpu][color]") {
    const auto opacity = GENERATE(0.25F, 0.75F, 1.0F);
    const auto alpha = GENERATE(0.5F, 1.0F);
    constexpr std::array backdrop{0.25F, 0.875F, 0.375F, 1.0F};
    constexpr std::array opaque{0.75F, 0.125F, 0.5F, 1.0F};
    const std::array source{opaque[0] * alpha, opaque[1] * alpha, opaque[2] * alpha, alpha};
    constexpr std::size_t samples = 4096;
    const auto actual = composite(
        std::vector(samples, backdrop), std::vector(samples, source), {.mode = blending_mode_code_dissolve, .opacity = opacity, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0});
    const auto probability = double(alpha) * double(opacity);
    const double deviation = std::sqrt(samples * probability * (1 - probability));
    CAPTURE(opacity, alpha);
    CHECK(std::ranges::all_of(actual, [&](const auto& value) { return value == backdrop || value == opaque; }));
    CHECK_THAT(double(std::ranges::count(actual, opaque)), Catch::Matchers::WithinAbs(samples * probability, 6 * deviation));
}
