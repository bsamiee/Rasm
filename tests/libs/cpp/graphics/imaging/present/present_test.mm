#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/present/present.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A cross-format copy preserves channel order and applies the destination range at every texel", "[gpu][present]") {
    const auto format = GENERATE(MTLPixelFormatRGBA16Float, MTLPixelFormatBGRA8Unorm);
    const bool floating = format == MTLPixelFormatRGBA16Float;
    const auto width = GENERATE(31UZ, 32UZ, 33UZ);
    const Image image{.extent = MTLSizeMake(width, 3, 1)};
    const auto input =
        std::views::indices(width * 3) | std::views::transform([](std::size_t pixel) { return std::array{-0.25F, static_cast<float>(pixel) / 128, 1.5F, 0.375F}; }) | std::ranges::to<std::vector>();
    const auto target = checked(image.gpu.texture(image.extent, format, MTLTextureUsageShaderWrite));
    const std::array textures{test::metal::Texture_binding{.index = 0, .texture = target}, test::metal::Texture_binding{.index = 1, .texture = image.plane(input, width)}};
    checked(image.gpu.dispatch("present_copy", image.extent, {}, {}, textures));
    const auto compare = [&]<typename Texel> {
        const auto actual = checked(image.gpu.read_texture<std::array<Texel, 4>>(target));
        std::ranges::for_each(std::views::indices(input.size()), [&](std::size_t pixel) {
            CAPTURE(pixel, width, format);
            const auto expected = floating ? input[pixel] : std::array{255.0F, std::round(input[pixel][1] * 255), 0.0F, std::round(input[pixel][3] * 255)};
            const auto channels = actual[pixel] | std::views::transform([](Texel value) static { return static_cast<float>(value); });
            CHECK_THAT(channels, Catch::Matchers::RangeEquals(expected));
        });
    };
    floating ? compare.template operator()<_Float16>() : compare.template operator()<std::uint8_t>();
}

TEST_CASE("The viewport intersects four crop edges with a directed half plane before flipping the image", "[gpu][present]") {
    const auto flip = GENERATE(0U, 1U);
    const Image image{.extent = MTLSizeMake(8, 8, 1)};
    const Present_uniforms settings{.opacity = 0.5F, .flipped = flip, .software_linear = 1, .half_plane = {.start = {0, 0.25F}, .end = {1, 0.75F}}, .clip = {0.125F, 0.125F, 0.875F, 0.625F}};
    const auto uniforms = checked(image.gpu.upload(std::array{settings}));
    const auto input = std::views::indices(64) | std::views::transform([](int pixel) {
        const int row = pixel / 8;
        return std::array{static_cast<float>(pixel % 8) / 8, static_cast<float>(row) / 8, 0.25F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto output = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
    const test::metal::Render_pass pass{
        .colors = {{.texture = output}},
        .draws = {
            {.vertex_entry = "present_vertex",
                .fragment_entry = "present_fragment",
                .vertex_buffers = {{.index = 0, .buffer = uniforms}},
                .fragment_buffers = {{.index = 0, .buffer = uniforms}},
                .fragment_textures = {{.index = 0, .texture = image.plane(input, 8)}}}
        }
    };
    const auto actual = checked(image.gpu.run(std::array{Step{pass}}).and_then([&](const auto&) { return image.gpu.read_texture<std::array<float, 4>>(output); }));
    std::ranges::for_each(std::views::indices(input.size()), [&](std::size_t pixel) {
        const auto x = pixel % 8;
        const auto y = pixel / 8;
        const bool visible = x >= 1 && x < 7 && y >= 1 && y < 5 && 2 * y < x + 4;
        const auto expected = visible ? std::array{static_cast<float>(x) / 16, static_cast<float>(flip != 0 ? 7 - y : y) / 16, 0.125F, 0.5F} : std::array<float, 4>{};
        CAPTURE(flip, x, y);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
    });
}

TEST_CASE("Projected sheets obey scene depth while a bad corner discards just its incident surface cells", "[gpu][present]") {
    @autoreleasepool {
        const auto [worn, site, corner, sheet, rejected] = GENERATE(table<bool, std::size_t, float, float, bool>(
            {{false, 0, 0, 2, false},
                {false, 0, 0, 3, true},
                {true, 4, 2.5F, 3, false},
                {true, 0, 2.625F, 3, true},
                {true, 8, 0, 3, true},
                {true, 2, -1, 3, true},
                {true, 6, std::numeric_limits<float>::infinity(), 3, true},
                {true, 1, std::numeric_limits<float>::quiet_NaN(), 3, true}}));
        const auto [flipped, software] = GENERATE(table<unsigned, unsigned>({{0, 1}, {1, 0}}));
        CAPTURE(worn, site, corner, sheet, flipped, software);
        const Image image{.extent = MTLSizeMake(8, 8, 1)};
        const auto device = image.gpu.device();
        NSError* error = nil;
        const auto path = test::metal::ns_string(TEST_METALLIB);
        const auto library = [device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
        REQUIRE(library != nil);
        const auto descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [library newFunctionWithName:@"present_projected_vertex"];
        descriptor.fragmentFunction = [library newFunctionWithName:@"present_projected_fragment"];
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        const auto compiled = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
        const auto pipeline = checked(test::metal::present(compiled, test::metal::Compute_failure::pipeline, "Projected sheet pipeline", error));
        const auto depth = [MTLDepthStencilDescriptor new];
        depth.depthCompareFunction = MTLCompareFunctionLessEqual;
        const auto state = [device newDepthStencilStateWithDescriptor:depth];
        REQUIRE(state != nil);
        const auto target = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
        const auto scene = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:target.width height:target.height mipmapped:NO];
        scene.storageMode = MTLStorageModePrivate;
        scene.usage = MTLTextureUsageRenderTarget;
        const auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.depthAttachment.texture = [device newTextureWithDescriptor:scene];
        REQUIRE(pass.depthAttachment.texture != nil);
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.clearDepth = 0.625;
        const std::array<std::array<_Float16, 4>, 4> light{{{0, 0, 1, 1}, {1, 0, 1, 1}, {0, 1, 1, 1}, {1, 1, 1, 1}}};
        const auto source = checked(image.gpu.texture(MTLSizeMake(2, 2, 1), MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{light})));
        const auto depths = std::views::indices(9UZ) | std::views::transform([&](std::size_t node) { return node == site ? corner : 2.0F; }) | std::ranges::to<std::vector>();
        const auto surface = checked(image.gpu.texture(MTLSizeMake(3, 3, 1), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{depths})));
        const auto camera = [] static {
            metal_camera_parameters value{};
            value.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
            value.lens.kind = metal_projection_code_orthographic;
            value.lens.width = 8;
            value.lens.height = 8;
            value.lens.size = {2, 2};
            return value;
        }();
        const auto columns = worn ? 2U : 1U;
        const Present_projected_uniforms uniforms{
            .world_to_clip = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, -0.25F, 0}, {0, 0, 0, 1}}},
            .camera = camera,
            .opacity = 0.5F,
            .sheet_depth = sheet,
            .silhouette_threshold = 0.5F,
            .columns = columns,
            .rows = columns,
            .worn = static_cast<std::uint32_t>(worn),
            .flipped = flipped,
            .software_linear = software
        };
        const auto queue = [device newCommandQueue];
        const auto command = [queue commandBuffer];
        const auto encoder = [command renderCommandEncoderWithDescriptor:pass];
        REQUIRE(encoder != nil);
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:state];
        [encoder setVertexTexture:surface atIndex:0];
        [encoder setFragmentTexture:source atIndex:0];
        [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6UZ * uniforms.columns * uniforms.rows];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        REQUIRE(command.status == MTLCommandBufferStatusCompleted);
        REQUIRE(command.error == nil);
        const auto actual = checked(image.gpu.read_texture<std::array<float, 4>>(target));
        const auto ramp = [](std::size_t coordinate) { return std::clamp((static_cast<float>(coordinate) - 1.5F) / 8, 0.0F, 0.5F); };
        std::ranges::for_each(std::views::indices(64UZ), [&](std::size_t pixel) {
            const auto x = pixel % 8;
            const auto y = pixel / 8;
            const auto sample_y = flipped != 0 ? 7 - y : y;
            const auto touches = [](std::size_t coordinate, std::size_t node) { return coordinate / 4 == node || coordinate / 4 + 1 == node; };
            const bool hole = rejected && (!worn || (touches(x, site % 3) && touches(sample_y, site / 3)));
            const auto expected = hole ? std::array<float, 4>{} : std::array{ramp(x), ramp(sample_y), 0.5F, 0.5F};
            CAPTURE(x, y);
            CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
        });
    }
}

}
