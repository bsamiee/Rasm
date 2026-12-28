#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <simd/conversion.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <expected>
#include <memory>
#include <random>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "graphics/reconstruction/frames.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float traced_share = 3.0F;
constexpr float level = 0.5F;
constexpr metal_packed_float4x4 still{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
constexpr metal_packed_float4x4 lens{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 0, 0.1F}, {0, 0, -1, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct View {
    id<MTLCommandQueue> queue;
    std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler{};
    std::array<id<MTLTexture>, 2> colors;
    id<MTLTexture> depth;
    id<MTLTexture> motion;
    id<MTLTexture> albedo;
    id<MTLTexture> normal;
    id<MTLTexture> roughness;
    id<MTLTexture> enlarged;
    id<MTLTexture> between;
    std::size_t drawn{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Operation>
auto call(auto... arguments) -> std::expected<void, std::string> {
    void* error = nullptr;
    const auto status = Operation(arguments..., &error);
    NSError* const reason = (__bridge_transfer NSError*)error;
    return status == scheduling_status_done ? std::expected<void, std::string>{} : std::unexpected{std::string{reason.localizedDescription.UTF8String}};
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto plane(id<MTLDevice> device, reconstruction_size size, std::invocable auto texel) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:size.width height:size.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
    std::vector<simd_half4> texels(std::size_t{size.width} * size.height);
    std::ranges::generate(texels, [&] { return simd_half(texel()); });
    [made replaceRegion:MTLRegionMake2D(0U, 0U, size.width, size.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:size.width * sizeof(simd_half4)];
    return made;
}

auto depths(id<MTLDevice> device, reconstruction_size size) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:size.width height:size.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
    const std::vector texels(std::size_t{size.width} * size.height, level);
    [made replaceRegion:MTLRegionMake2D(0U, 0U, size.width, size.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:size.width * sizeof(float)];
    return made;
}

auto target(id<MTLDevice> device, Extent extent) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    return [device newTextureWithDescriptor:descriptor];
}

auto view_of(id<MTLDevice> device, Extent extent) -> std::expected<View, std::string> {
    const auto size = reconstruction_render_size(device, {.width = extent.width, .height = extent.height}, traced_share);
    std::mt19937 engine{extent.width * 31U + extent.height};
    std::uniform_real_distribution<float> light{0.0F, 2.0F * level};
    const auto noisy = [&] {
        const auto drawn = light(engine);
        return simd_float4{drawn, drawn, drawn, 1};
    };
    const auto even = [](simd_float4 value) static { return [value] { return value; }; };
    View view{
        .queue = [device newCommandQueue],
        .colors = {plane(device, size, noisy), plane(device, size, noisy)},
        .depth = depths(device, size),
        .motion = plane(device, size, even({0, 0, 0, 0})),
        .albedo = plane(device, size, even({level, level, level, 1})),
        .normal = plane(device, size, even({0, 0, 1, 0})),
        .roughness = plane(device, size, even({1, 0, 0, 0})),
        .enlarged = target(device, extent),
        .between = target(device, extent)
    };
    return call<reconstruction_scaler_create>(static_cast<id<MTLDevice>>(device), std::out_ptr(view.scaler)).transform([&] { return std::move(view); });
}

auto draw(View& view, bool interpolates, bool resets) -> std::expected<double, std::string> {
    @autoreleasepool {
        const reconstruction_guides guides{.diffuse_albedo = view.albedo, .specular_albedo = view.albedo, .normal = view.normal, .roughness = view.roughness};
        const reconstruction_interval interval{.seconds = 1.0F / 60.0F};
        const reconstruction_frame frame{
            .color = view.colors[resets ? 0U : view.drawn % view.colors.size()],
            .output = view.enlarged,
            .motion = view.motion,
            .depth = view.depth,
            .guides = &guides,
            .world_to_view = still,
            .view_to_clip = lens,
            .depth_reversed = 1U,
            .reset = resets ? 1U : 0U
        };
        auto between = frame;
        between.color = view.enlarged;
        between.output = view.between;
        between.interval = &interval;
        const id<MTLCommandBuffer> commands = [view.queue commandBuffer];
        const auto encode = [&](const reconstruction_frame& stated) {
            return call<reconstruction_scaler_encode>(view.scaler.get(), &stated, static_cast<id<NSObject>>(commands), static_cast<void**>(nullptr));
        };
        return encode(frame).and_then([&] { return interpolates ? encode(between) : std::expected<void, std::string>{}; }).and_then([&] -> std::expected<double, std::string> {
            ++view.drawn;
            [commands commit];
            [commands waitUntilCompleted];
            return commands.status == MTLCommandBufferStatusCompleted ? std::expected<double, std::string>{commands.GPUEndTime - commands.GPUStartTime}
                                                                      : std::unexpected{std::string{commands.error.localizedDescription.UTF8String}};
        });
    }
}

auto levels(const View& view, id<MTLTexture> picture) -> std::vector<simd_half4> {
    const auto row = picture.width * sizeof(simd_half4);
    const id<MTLBuffer> bytes = [picture.device newBufferWithLength:row * picture.height options:MTLResourceStorageModeShared];
    const id<MTLCommandBuffer> commands = [view.queue commandBuffer];
    const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
    [encoder copyFromTexture:picture
                     sourceSlice:0U
                     sourceLevel:0U
                    sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                      sourceSize:MTLSizeMake(picture.width, picture.height, 1U)
                        toBuffer:bytes
               destinationOffset:0U
          destinationBytesPerRow:row
        destinationBytesPerImage:row * picture.height];
    [encoder endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return test::metal::buffer_span<const simd_half4>(bytes) | std::ranges::to<std::vector>();
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto reconstruct(benchmark::State& state, bool interpolates) -> void {
    const auto measured = test::metal::default_device().transform_error(described).and_then([&](id<MTLDevice> device) { return view_of(device, extent_of(state)); }).and_then([&](View view) {
        auto submit = [&] { return draw(view, interpolates, false); };
        return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); }).and_then([&] { return draw(view, interpolates, true); }).transform([&](double) {
            const auto seen = levels(view, interpolates ? view.between : view.enlarged);
            record_digest(state, digest(seen));
            const auto mean = std::ranges::fold_left(seen, 0.0, [](double sum, simd_half4 texel) static { return sum + static_cast<double>(texel.x); }) / static_cast<double>(seen.size());
            return std::abs(mean - static_cast<double>(level)) < 0.1 * static_cast<double>(level);
        });
    });
    verify(state, measured.value_or(false), measured.error_or("The view lost the light it was drawn with"));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    constexpr std::array<Extent, 2> outputs{{{.width = 2560U, .height = 1440U}, {.width = 3840U, .height = 2160U}}};
    sized(*benchmark::RegisterBenchmark("reconstruction/view/enlarged", reconstruct, false), outputs);
    sized(*benchmark::RegisterBenchmark("reconstruction/view/interpolated", reconstruct, true), outputs);
}

}
