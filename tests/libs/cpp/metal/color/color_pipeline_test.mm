#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/NSError.h>
#import <Foundation/NSString.h>
#import <Foundation/NSURL.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLComputeCommandEncoder.h>
#import <Metal/MTLComputePipeline.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "metal/compute_harness.hpp"
#include "metal/shaders/compute/color/composite.h"

using namespace rasm::test;
using namespace rasm::test::metal;
using Catch::Matchers::WithinAbs;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Pixel = std::array<float, 4>;
using Reference = std::array<double, 4>;
using Transfer_sample = std::array<float, 2>;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double fp32_tolerance = 2e-6;
constexpr double transfer_tolerance = 2e-5;
constexpr double pq_relative_tolerance = 2e-4;
constexpr double gamut_inverse_tolerance = 3e-4;
constexpr float unwritten = -9999.0F;
constexpr float nan_value = std::numeric_limits<float>::quiet_NaN();
constexpr Pixel sentinel{unwritten, unwritten, unwritten, unwritten};
static_assert(sizeof(Pixel) == 4 * sizeof(float) && sizeof(Transfer_sample) == 2 * sizeof(float));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GPU]

constexpr auto require_value = [](auto outcome) {
    INFO(outcome.error_or(Compute_error{}).detail);
    REQUIRE(outcome.has_value());
    return *std::move(outcome);
};

template <typename Output = Pixel, std::ranges::contiguous_range Inputs>
auto compute(std::string_view entry, const Inputs& input) -> std::vector<Output> {
    @autoreleasepool {
        const auto harness = require_value(Compute_harness::open(RASM_TEST_METALLIB));
        const auto source = require_value(harness.buffer(std::as_bytes(std::span{input})));
        constexpr auto guard = []<std::size_t... Index>(std::index_sequence<Index...>) {
            return Output{(static_cast<void>(Index), unwritten)...};
        }(std::make_index_sequence<std::tuple_size_v<Output>>{});
        constexpr std::size_t padding = sizeof(Pixel) / sizeof(Output);
        const std::vector initialized(input.size() + 2 * padding, guard);
        const auto destination = require_value(harness.buffer(std::as_bytes(std::span{initialized})));
        const std::array bindings{
            Buffer_binding{.index = 0, .buffer = source},
            Buffer_binding{.index = 1, .buffer = destination, .offset = padding * sizeof(Output)},
        };
        const auto dispatched = harness.dispatch(entry, MTLSizeMake(input.size(), 1, 1), bindings);
        INFO(dispatched.error_or(Compute_error{}).detail);
        REQUIRE(dispatched.has_value());
        const auto observed = require_value(harness.read<Output>(destination));
        REQUIRE(observed.size() == initialized.size());
        CHECK(std::ranges::equal(observed | std::views::take(padding), initialized | std::views::take(padding)));
        CHECK(std::ranges::equal(observed | std::views::drop(input.size() + padding), initialized | std::views::take(padding)));
        return observed | std::views::drop(padding) | std::views::take(input.size()) | std::ranges::to<std::vector>();
    }
}

constexpr auto composite = [](std::span<const Pixel> backdrop, std::span<const Pixel> source, Composited_parameters parameters, rasm_metal_grid_origin origin = {}) -> std::vector<Pixel> {
    @autoreleasepool {
        REQUIRE(backdrop.size() == source.size());
        REQUIRE(origin.x < source.size());
        REQUIRE(origin.y == 0U);
        const auto harness = require_value(Compute_harness::open(RASM_TEST_METALLIB));
        const auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:source.size() height:1 mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLRegion region = MTLRegionMake1D(0, source.size());
        const auto texture = [&](std::span<const Pixel> pixels) {
            const id<MTLTexture> result = [harness.device() newTextureWithDescriptor:descriptor];
            REQUIRE(result != nil);
            [result replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:pixels.size_bytes()];
            return result;
        };
        const std::vector initialized(source.size(), sentinel);
        const auto under = texture(backdrop);
        const auto over = texture(source);
        const auto output = texture(initialized);

        NSError* error = nil;
        const auto url = [NSURL fileURLWithPath:@RASM_TEST_METALLIB];
        const id<MTLLibrary> library = [harness.device() newLibraryWithURL:url error:&error];
        INFO(std::string_view{error == nil ? "" : error.localizedDescription.UTF8String});
        REQUIRE(library != nil);
        const id<MTLFunction> function = [library newFunctionWithName:@"composited"];
        REQUIRE(function != nil);
        const id<MTLComputePipelineState> pipeline = [harness.device() newComputePipelineStateWithFunction:function error:&error];
        INFO(std::string_view{error == nil ? "" : error.localizedDescription.UTF8String});
        REQUIRE(pipeline != nil);
        const id<MTLCommandBuffer> commands = [harness.queue() commandBuffer];
        const id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        REQUIRE(encoder != nil);
        [encoder setComputePipelineState:pipeline];
        [encoder setTexture:output atIndex:0];
        [encoder setTexture:under atIndex:1];
        [encoder setTexture:over atIndex:2];
        [encoder setBytes:&parameters length:sizeof(parameters) atIndex:0];
        [encoder setBytes:&origin length:sizeof(origin) atIndex:1];
        const auto width = source.size() - origin.x;
        [encoder dispatchThreads:MTLSizeMake(width, 1, 1) threadsPerThreadgroup:MTLSizeMake(std::min(width, pipeline.threadExecutionWidth), 1, 1)];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        INFO(std::string_view{commands.error == nil ? "" : commands.error.localizedDescription.UTF8String});
        REQUIRE(commands.error == nil);
        REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
        auto observed = initialized;
        [output getBytes:observed.data() bytesPerRow:source.size_bytes() fromRegion:region mipmapLevel:0];
        return observed;
    }
};

// --- [REFERENCE]

constexpr auto luminance = [](const auto& pixel) { return 0.30 * static_cast<double>(pixel[0]) + 0.59 * static_cast<double>(pixel[1]) + 0.11 * static_cast<double>(pixel[2]); };

constexpr auto saturation = [](const auto& pixel) {
    const auto rgb = pixel | std::views::take(3);
    return static_cast<double>(std::ranges::max(rgb)) - static_cast<double>(std::ranges::min(rgb));
};

constexpr auto hlg_scene = [](double signal) {
    constexpr double a = 0.17883277;
    constexpr double b = 1.0 - 4.0 * a;
    const double c = 0.5 - a * std::log(4.0 * a);
    return signal <= 0.5 ? std::pow(signal / std::sqrt(3.0), 2.0) : (std::exp((signal - c) / a) + b) / 12.0;
};

constexpr auto acescc_code = [](double light) {
    constexpr double toe = 0x1p-16;
    return (std::log2(std::max(toe, light < 2.0 * toe ? toe + light / 2.0 : light)) + 9.72) / 17.52;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

TEST_CASE("ST 2084 PQ anchors and negative light clamp survive GPU encoding and decoding", "[gpu][color]") {
    const auto [nits, signal] = GENERATE(table<float, double>({
        {0.0F, 0.0000007309559026},
        {100.0F, 0.508078421517399},
        {1000.0F, 0.751827096247041},
        {10000.0F, 1.0},
        {-100.0F, 0.0000007309559026},
    }));
    const float white = GENERATE(100.0F, 200.0F);
    const double light = static_cast<double>(std::max(nits, 0.0F)) / static_cast<double>(white);
    CAPTURE(nits, signal, white);
    const auto actual = compute<Transfer_sample>("pq_probe", std::views::single(Pixel{nits / white, static_cast<float>(signal), white, 10000.0F})).front();
    CHECK_THAT(actual[0], Catch::Matchers::WithinAbs(signal, 1e-9) || Catch::Matchers::WithinRel(signal, pq_relative_tolerance));
    CHECK_THAT(actual[1], WithinAbs(light, transfer_tolerance) || Catch::Matchers::WithinRel(light, pq_relative_tolerance));
}

TEST_CASE("PQ negative signal decodes to black rather than a nonfinite luminance", "[gpu][color]") {
    const auto actual = compute<Transfer_sample>("pq_probe", std::views::single(Pixel{0.0F, -0.1F, 100.0F, 10000.0F})).front();
    CHECK_THAT(actual, ApproxVec(std::array{0.0000007309559026, 0.0}, 1e-9, transfer_tolerance));
}

TEST_CASE("BT.2100 HLG transfer preserves the square-root and logarithmic seam", "[gpu][color]") {
    const float signal = GENERATE(0.0F, 0.125F, 0.4999F, 0.5F, 0.5001F, 0.75F, 1.0F);
    const double scene = hlg_scene(static_cast<double>(signal));
    CAPTURE(signal, scene);
    const auto actual = compute<Transfer_sample>("hlg_probe", std::views::single(Pixel{static_cast<float>(scene), signal, 0.0F, 0.0F})).front();
    CHECK_THAT(actual, ApproxVec(std::array{static_cast<double>(signal), scene}, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("BT.2100 HLG OOTF scales chromatic and seam-adjacent signals by scene luminance", "[gpu][color]") {
    const Pixel signal = GENERATE(Pixel{0.4999F, 0.5F, 0.5001F, 1000.0F}, Pixel{0.75F, 0.25F, 0.875F, 2000.0F}, Pixel{0.25F, 0.25F, 0.25F, 500.0F});
    CAPTURE(signal);
    const Reference scene{hlg_scene(static_cast<double>(signal[0])), hlg_scene(static_cast<double>(signal[1])), hlg_scene(static_cast<double>(signal[2])), 1.0};
    const double y = 0.2627 * scene[0] + 0.6780 * scene[1] + 0.0593 * scene[2];
    const double gamma = 1.2 + 0.42 * std::log10(static_cast<double>(signal[3]) / 1000.0);
    const double gain = std::pow(y, gamma) / y;
    const Reference expected{scene[0] * gain, scene[1] * gain, scene[2] * gain, static_cast<double>(signal[3])};
    const auto display = compute("hlg_display", std::views::single(signal));
    CHECK_THAT(display.front(), ApproxVec(expected, fp32_tolerance, transfer_tolerance));
    const Pixel reference_display{static_cast<float>(expected[0]), static_cast<float>(expected[1]), static_cast<float>(expected[2]), signal[3]};
    CHECK_THAT(compute("hlg_signal", std::views::single(reference_display)).front(), ApproxVec(signal, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("ACEScc encoding maps the toe and its two sides to the published log2 scale", "[gpu][color]") {
    constexpr float toe = 0x1p-16F;
    const float light = GENERATE_COPY(-1.0F, 0.0F, toe / 2.0F, toe, 2.0F * toe * 0.99F, 2.0F * toe, 2.0F * toe * 1.01F, 0.18F, 1.0F, 65504.0F);
    const double signal = acescc_code(static_cast<double>(light));
    const double bounded = static_cast<double>(std::max(light, 0.0F));
    CAPTURE(light, signal);
    const auto actual = compute<Transfer_sample>("acescc_probe", std::views::single(Pixel{light, static_cast<float>(signal), 0.0F, 0.0F})).front();
    CHECK_THAT(actual, ApproxVec(std::array{signal, bounded}, 1e-7, transfer_tolerance));
}

TEST_CASE("ACEScc decoding clamps above the largest half-float and preserves NaN in both directions", "[gpu][color]") {
    const auto actual = compute<Transfer_sample>("acescc_probe", std::array{Pixel{nan_value, 2.0F, 0.0F, 0.0F}, Pixel{1.0F, nan_value, 0.0F, 0.0F}});
    CHECK(std::isnan(actual[0][0]));
    CHECK_THAT(actual[0][1], WithinAbs(65504.0, 0.0));
    CHECK(std::isnan(actual[1][1]));
}

TEST_CASE("Camera log remains continuous and invertible across its linear join", "[gpu][color]") {
    const float light = GENERATE(-0.5F, 0.0F, 0.4999F, 0.5F, 0.5001F, 1.5F);
    const double x = static_cast<double>(light);
    const double signal = x <= 0.5 ? 0.375 + 0.75 * x : 0.75 + 0.5 * std::log2(x + 0.5);
    CAPTURE(light, signal);
    const auto actual = compute<Transfer_sample>("camera_log_probe", std::views::single(Pixel{light, static_cast<float>(signal), 0.0F, 0.0F})).front();
    CHECK_THAT(actual, ApproxVec(std::array{signal, x}, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("Exponent transforms preserve their declared negative-domain extension and moncurve join", "[gpu][color]") {
    const auto [entry, light, signal, decoded] = GENERATE(table<std::string_view, float, double, double>({
        {"exponent_basic", -0.5F, 0.0, 0.0},
        {"exponent_basic", 0.5F, 0.25, 0.5},
        {"exponent_mirror", -0.5F, -0.25, -0.5},
        {"exponent_pass", -0.5F, -0.5, -0.5},
        {"exponent_pass", 0.5F, 0.25, 0.5},
        {"exponent_mon", 0.125F, 0.08, 0.125},
        {"exponent_mon", 0.2499F, 0.159936, 0.2499},
        {"exponent_mon", 0.25F, 0.16, 0.25},
        {"exponent_mon", 0.2501F, 0.1600640064, 0.2501},
        {"exponent_mon", 0.75F, 0.64, 0.75},
        {"exponent_mon_mirror", -0.125F, -0.08, -0.125},
        {"exponent_mon_mirror", -0.75F, -0.64, -0.75},
    }));
    CAPTURE(entry, light, signal);
    const auto actual = compute<Transfer_sample>(entry, std::views::single(Pixel{light, static_cast<float>(signal), 0.0F, 0.0F})).front();
    CHECK_THAT(actual, ApproxVec(std::array{signal, decoded}, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("ACES Reference Gamut Compression fixes neutrals and maps each published limit to zero", "[gpu][color]") {
    const auto [source, expected] = GENERATE(table<Pixel, Reference>({
        {{0.0F, 0.0F, 0.0F, 1.0F}, {0.0, 0.0, 0.0, 1.0}},
        {{0.75F, 0.75F, 0.75F, 1.0F}, {0.75, 0.75, 0.75, 1.0}},
        {{-0.25F, -0.25F, -0.25F, 1.0F}, {-0.25, -0.25, -0.25, 1.0}},
        {{1.0F, 0.25F, 0.5F, 1.0F}, {1.0, 0.25, 0.5, 1.0}},
        {{-0.147F, 1.0F, -0.312F, 1.0F}, {0.0, 1.0, 0.0, 1.0}},
        {{1.0F, -0.264F, 0.5F, 1.0F}, {1.0, 0.0, 0.5, 1.0}},
        {{1.0F, -0.1F, -0.2F, 1.0F}, {1.0, 0.03348334022603994, 0.008588461205588094, 1.0}},
        {{1.0F, -0.6F, 0.03F, 1.0F}, {1.0, -0.03392929354671348, 0.05773075715265441, 1.0}},
        {{0.4F, 0.25F, -0.8F, 1.0F}, {0.4, 0.25, -0.008812740805968278, 1.0}},
    }));
    CAPTURE(source, expected);
    const auto compressed = compute("gamut_forward", std::views::single(source));
    CHECK_THAT(compressed.front(), ApproxVec(expected, fp32_tolerance, transfer_tolerance));
    const auto rgb = compressed.front() | std::views::take(3);
    CHECK_THAT(std::ranges::max(rgb), WithinAbs(static_cast<double>(std::ranges::max(source | std::views::take(3))), fp32_tolerance));
    const Pixel reference{static_cast<float>(expected[0]), static_cast<float>(expected[1]), static_cast<float>(expected[2]), static_cast<float>(expected[3])};
    CHECK_THAT(compute("gamut_inverse", std::views::single(reference)).front(), ApproxVec(source, transfer_tolerance, gamut_inverse_tolerance));
}

TEST_CASE("ACES RGC inverse leaves distances beyond its asymptote unchanged", "[gpu][color]") {
    const Pixel color = GENERATE(Pixel{-1.0F, 1.0F, -1.0F, 1.0F}, Pixel{1.0F, -1.0F, -1.0F, 1.0F});
    CAPTURE(color);
    CHECK_THAT(compute("gamut_inverse", std::views::single(color)).front(), ApproxVec(color, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Opaque compositing evaluates every declared blend mode on asymmetric colors", "[gpu][color]") {
    constexpr Pixel backdrop{0.125F, 0.5F, 0.875F, 1.0F};
    constexpr Pixel source{0.75F, 0.25F, 0.375F, 1.0F};
    constexpr std::array<std::pair<Blending_mode_code, Reference>, magic_enum::enum_count<Blending_mode_code>()> rows{{
        {blending_mode_code_normal, {0.75, 0.25, 0.375, 1.0}},
        {blending_mode_code_multiply, {0.09375, 0.125, 0.328125, 1.0}},
        {blending_mode_code_screen, {0.78125, 0.625, 0.921875, 1.0}},
        {blending_mode_code_overlay, {0.1875, 0.25, 0.84375, 1.0}},
        {blending_mode_code_darken, {0.125, 0.25, 0.375, 1.0}},
        {blending_mode_code_lighten, {0.75, 0.5, 0.875, 1.0}},
        {blending_mode_code_color_dodge, {0.5, 2.0 / 3.0, 1.0, 1.0}},
        {blending_mode_code_color_burn, {0.0, 0.0, 2.0 / 3.0, 1.0}},
        {blending_mode_code_hard_light, {0.5625, 0.25, 0.65625, 1.0}},
        {blending_mode_code_soft_light, {0.234375, 0.375, 0.84765625, 1.0}},
        {blending_mode_code_difference, {0.625, 0.25, 0.5, 1.0}},
        {blending_mode_code_exclusion, {0.6875, 0.5, 0.59375, 1.0}},
        {blending_mode_code_hue, {0.933125, 0.183125, 0.370625, 1.0}},
        {blending_mode_code_saturation, {0.22625, 0.47625, 0.72625, 1.0}},
        {blending_mode_code_color, {0.765, 0.265, 0.39, 1.0}},
        {blending_mode_code_luminosity, {0.11, 0.485, 0.86, 1.0}},
        {blending_mode_code_add, {0.875, 0.75, 1.25, 1.0}},
        {blending_mode_code_subtract, {-0.625, 0.25, 0.5, 1.0}},
        {blending_mode_code_divide, {1.0 / 6.0, 2.0, 7.0 / 3.0, 1.0}},
        {blending_mode_code_linear_light, {0.625, 0.0, 0.625, 1.0}},
        {blending_mode_code_dissolve, {0.75, 0.25, 0.375, 1.0}},
        {blending_mode_code_linear_burn, {-0.125, -0.25, 0.25, 1.0}},
        {blending_mode_code_darker_color, {0.75, 0.25, 0.375, 1.0}},
        {blending_mode_code_lighter_color, {0.125, 0.5, 0.875, 1.0}},
        {blending_mode_code_vivid_light, {0.25, 0.0, 5.0 / 6.0, 1.0}},
        {blending_mode_code_pin_light, {0.5, 0.5, 0.75, 1.0}},
        {blending_mode_code_hard_mix, {0.0, 0.0, 1.0, 1.0}},
    }};
    static_assert(std::ranges::equal(rows | std::views::keys, magic_enum::enum_values<Blending_mode_code>()));
    const auto [mode, expected] = GENERATE_COPY(from_range(rows));
    CAPTURE(magic_enum::enum_name(mode), backdrop, source);
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), ApproxVec(expected, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Blend modes resolve their piecewise boundaries and whole-color selections", "[gpu][color]") {
    const auto [mode, backdrop, source, expected] = GENERATE(table<Blending_mode_code, Pixel, Pixel, Reference>({
        {blending_mode_code_color_dodge, {0.0F, 0.25F, 1.0F, 1.0F}, {1.0F, 1.0F, 0.0F, 1.0F}, {0.0, 1.0, 1.0, 1.0}},
        {blending_mode_code_color_burn, {1.0F, 0.25F, 0.0F, 1.0F}, {0.0F, 0.0F, 1.0F, 1.0F}, {1.0, 0.0, 0.0, 1.0}},
        {blending_mode_code_divide, {0.25F, 0.0F, 0.75F, 1.0F}, {0.0F, 0.0F, 0.5F, 1.0F}, {0.25, 0.0, 1.5, 1.0}},
        {blending_mode_code_darker_color, {0.75F, 0.25F, 0.125F, 1.0F}, {0.125F, 0.875F, 0.625F, 1.0F}, {0.75, 0.25, 0.125, 1.0}},
        {blending_mode_code_lighter_color, {0.75F, 0.25F, 0.125F, 1.0F}, {0.125F, 0.875F, 0.625F, 1.0F}, {0.125, 0.875, 0.625, 1.0}},
        {blending_mode_code_hard_mix, {0.25F, 0.625F, 0.875F, 1.0F}, {0.75F, 0.25F, 0.25F, 1.0F}, {1.0, 0.0, 1.0, 1.0}},
        {blending_mode_code_soft_light, {0.2499F, 0.25F, 0.2501F, 1.0F}, {0.4999F, 0.5F, 0.5001F, 1.0F}, {0.249862510002, 0.25, 0.25015, 1.0}},
        {blending_mode_code_soft_light, {0.2499F, 0.25F, 0.2501F, 1.0F}, {0.875F, 0.875F, 0.875F, 1.0F}, {0.437399999988, 0.4375, 0.4375999925015, 1.0}},
        {blending_mode_code_soft_light, {0.125F, 0.25F, 0.375F, 1.0F}, {0.875F, 0.875F, 0.875F, 1.0F}, {0.2890625, 0.4375, 0.5530293267718458, 1.0}},
        {blending_mode_code_overlay, {0.5F, 0.0F, 1.0F, 1.0F}, {0.75F, 0.25F, 0.375F, 1.0F}, {0.75, 0.0, 1.0, 1.0}},
        {blending_mode_code_hard_light, {0.75F, 0.25F, 0.375F, 1.0F}, {0.5F, 0.0F, 1.0F, 1.0F}, {0.75, 0.0, 1.0, 1.0}},
    }));
    CAPTURE(magic_enum::enum_name(mode), backdrop, source);
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), ApproxVec(expected, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Nonseparable PDF blend modes retain their target luminance and saturation when unclipped", "[gpu][color]") {
    constexpr Pixel backdrop{0.25F, 0.5F, 0.65F, 1.0F};
    constexpr Pixel source{0.625F, 0.375F, 0.4375F, 1.0F};
    const auto [mode, target_lum, target_sat] = GENERATE_COPY(table<Blending_mode_code, double, double>({
        {blending_mode_code_hue, luminance(backdrop), saturation(backdrop)},
        {blending_mode_code_saturation, luminance(backdrop), saturation(source)},
        {blending_mode_code_color, luminance(backdrop), saturation(source)},
        {blending_mode_code_luminosity, luminance(source), saturation(backdrop)},
    }));
    CAPTURE(magic_enum::enum_name(mode), backdrop, source);
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U}).front();
    CHECK_THAT(luminance(actual), WithinAbs(target_lum, fp32_tolerance));
    CHECK_THAT(saturation(actual), WithinAbs(target_sat, fp32_tolerance));
    CHECK(std::ranges::all_of(actual | std::views::take(3), [](float channel) { return channel >= 0.0F && channel <= 1.0F; }));
}

TEST_CASE("PDF clip_color intersects the color ray with the unit cube without changing luminance", "[gpu][color]") {
    const auto [shifted, expected] = GENERATE(table<Pixel, Reference>({
        {{-0.4F, 0.65F, 0.7F, 0.3405F}, {0.0, 0.48281566509115464, 0.5058068872383524, 0.3405}},
        {{0.5F, 0.6F, 1.5F, 0.669F}, {0.601684717208183, 0.6415162454873646, 1.0, 0.669}},
        {{-0.8F, 0.75F, 1.4F, 0.3565F}, {0.0, 0.4777993947254648, 0.6781668828361436, 0.3565}},
        {{-0.1F, 0.9F, 2.0F, 0.721F}, {0.5419077404222048, 0.7600469116497264, 1.0, 0.721}},
    }));
    CAPTURE(shifted);
    const auto actual = compute("clip_probe", std::views::single(shifted)).front();
    CHECK_THAT(actual, ApproxVec(expected, fp32_tolerance, fp32_tolerance));
    CHECK_THAT(luminance(actual), WithinAbs(luminance(shifted), fp32_tolerance));
    CHECK(std::ranges::all_of(actual | std::views::take(3), [](float channel) { return channel >= -static_cast<float>(fp32_tolerance) && channel <= 1.0F + static_cast<float>(fp32_tolerance); }));
}

TEST_CASE("Porter-Duff operators integrate the source-only overlap and destination-only regions", "[gpu][color]") {
    constexpr std::array source_color{0.75, 0.125, 0.5};
    constexpr std::array backdrop_color{0.25, 0.875, 0.375};
    constexpr std::array<std::tuple<Pixel_alpha_composition_mode_code, bool, bool, bool, bool>, magic_enum::enum_count<Pixel_alpha_composition_mode_code>()> rows{{
        {pixel_alpha_composition_mode_code_src_over, true, true, true, false},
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
        {pixel_alpha_composition_mode_code_plus, true, true, true, true},
    }};
    static_assert(std::ranges::equal(rows | std::views::transform([](const auto& row) { return std::get<0>(row); }), magic_enum::enum_values<Pixel_alpha_composition_mode_code>()));
    const auto [mode, source_only, source_overlap, backdrop_only, backdrop_overlap] = GENERATE_COPY(from_range(rows));
    constexpr std::array alphas{std::pair{0.0, 0.0},
                                std::pair{0.0, 0.625},
                                std::pair{0.0, 1.0},
                                std::pair{0.375, 0.0},
                                std::pair{0.375, 0.625},
                                std::pair{0.375, 1.0},
                                std::pair{1.0, 0.0},
                                std::pair{1.0, 0.625},
                                std::pair{1.0, 1.0}};
    const auto premultiplied = [](const auto& colors, double alpha) {
        return Pixel{static_cast<float>(colors[0] * alpha), static_cast<float>(colors[1] * alpha), static_cast<float>(colors[2] * alpha), static_cast<float>(alpha)};
    };
    const auto source = alphas | std::views::transform([&](const auto& pair) { return premultiplied(source_color, std::get<0>(pair)); }) | std::ranges::to<std::vector>();
    const auto backdrop = alphas | std::views::transform([&](const auto& pair) { return premultiplied(backdrop_color, std::get<1>(pair)); }) | std::ranges::to<std::vector>();
    const auto result = composite(backdrop, source, {.mode = blending_mode_code_normal, .opacity = 1.0F, .alpha = mode, .masks = 0U});
    REQUIRE(result.size() == alphas.size());
    for (const auto [alpha, actual] : std::views::zip(alphas, result)) {
        const auto [a, b] = alpha;
        const double intersection = a * b;
        const double src = (source_only ? a - intersection : 0.0) + (source_overlap ? intersection : 0.0);
        const double dst = (backdrop_only ? b - intersection : 0.0) + (backdrop_overlap ? intersection : 0.0);
        const Reference expected{
            src * source_color[0] + dst * backdrop_color[0],
            src * source_color[1] + dst * backdrop_color[1],
            src * source_color[2] + dst * backdrop_color[2],
            std::min(1.0, src + dst),
        };
        CAPTURE(magic_enum::enum_name(mode), a, b);
        CHECK_THAT(actual, ApproxVec(expected, fp32_tolerance, fp32_tolerance));
    }
}

TEST_CASE("Partial opacity weights the source-only and overlapping regions of a multiply blend", "[gpu][color]") {
    const auto [opacity, expected] = GENERATE(table<float, Pixel>({
        {0.0F, {0.125F, 0.25F, 0.375F, 0.5F}},
        {0.5F, {0.2109375F, 0.234375F, 0.390625F, 0.625F}},
        {1.0F, {0.296875F, 0.21875F, 0.40625F, 0.75F}},
    }));
    constexpr Pixel backdrop{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr Pixel source{0.375F, 0.125F, 0.25F, 0.5F};
    CAPTURE(opacity, backdrop, source);
    const auto actual = composite(
        std::views::single(backdrop), std::views::single(source), {.mode = blending_mode_code_multiply, .opacity = opacity, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), ApproxVec(expected, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Offset compositing writes only the dispatched pixels and ignores hidden transparent colors", "[gpu][color]") {
    constexpr std::array backdrop{
        Pixel{0.25F, 0.125F, 0.5F, 1.0F},
        Pixel{0.0F, 0.25F, 0.0F, 0.25F},
        Pixel{0.125F, 0.25F, 0.375F, 0.5F},
        Pixel{0.75F, 0.125F, 0.25F, 0.0F},
    };
    constexpr std::array source{
        Pixel{0.75F, 0.25F, 0.125F, 1.0F},
        Pixel{0.5F, 0.0F, 0.0F, 0.5F},
        Pixel{0.25F, 0.5F, 0.75F, 0.0F},
        Pixel{0.375F, 0.125F, 0.25F, 0.5F},
    };
    const auto actual = composite(backdrop, source, {.mode = blending_mode_code_normal, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U}, {.x = 1U, .y = 0U});
    const std::array expected{sentinel, Pixel{0.5F, 0.125F, 0.0F, 0.625F}, backdrop[2], source[3]};
    REQUIRE(actual.size() == expected.size());
    for (const auto [got, want] : std::views::zip(actual, expected)) {
        CHECK_THAT(got, ApproxVec(want, fp32_tolerance, fp32_tolerance));
    }
}

TEST_CASE("Dissolve chooses covered or uncovered pixels rather than interpolating colors", "[gpu][color]") {
    constexpr Pixel backdrop{0.25F, 0.875F, 0.375F, 1.0F};
    constexpr Pixel source{0.75F, 0.125F, 0.5F, 1.0F};
    constexpr std::size_t samples = 257;
    const auto actual = composite(
        std::vector(samples, backdrop), std::vector(samples, source), {.mode = blending_mode_code_dissolve, .opacity = 0.5F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK(std::ranges::all_of(actual, [&](const Pixel& value) { return value == backdrop || value == source; }));
    CHECK(std::ranges::contains(actual, source));
    CHECK(std::ranges::contains(actual, backdrop));
}

TEST_CASE("Association and unassociation preserve straight color across partial and endpoint alpha", "[gpu][color]") {
    const auto [straight, premultiplied] = GENERATE(table<Pixel, Pixel>({
        {{0.75F, -0.25F, 2.0F, 0.25F}, {0.1875F, -0.0625F, 0.5F, 0.25F}},
        {{0.75F, -0.25F, 2.0F, 0.875F}, {0.65625F, -0.21875F, 1.75F, 0.875F}},
        {{0.75F, -0.25F, 2.0F, 0.0F}, {0.75F, -0.25F, 2.0F, 0.0F}},
        {{0.75F, -0.25F, 2.0F, 1.0F}, {0.75F, -0.25F, 2.0F, 1.0F}},
    }));
    CAPTURE(straight, premultiplied);
    const auto associated_pixels = compute("associate_probe", std::views::single(straight));
    CHECK_THAT(associated_pixels.front(), ApproxVec(premultiplied, fp32_tolerance, fp32_tolerance));
    CHECK_THAT(compute("unassociate_probe", std::views::single(premultiplied)).front(), ApproxVec(straight, fp32_tolerance, fp32_tolerance));
}
