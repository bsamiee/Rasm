#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <random>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "graphics/reconstruction/frames.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/camera.h"
#include "metal/buffer.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float traced_share = 3.0F;
constexpr float level = 0.5F;
constexpr shading_camera_view ahead{
    .camera = {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}}, .lens = {.kind = shading_camera_projection_rectilinear, .size = {2.0F, 2.0F}}},
    .depth = {.scale = 10.0F, .reciprocal = 1U}
};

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

// --- [FIXTURES] ------------------------------------------------------------------------

auto plane(id<MTLDevice> device, Extent extent, MTLPixelFormat format, MTLStorageMode storage) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = storage;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    return [device newTextureWithDescriptor:descriptor];
}

auto view_of(id<MTLDevice> device, Extent extent) -> std::expected<View, std::string> {
    const auto size = reconstruction_render_size(device, {.width = extent.width, .height = extent.height}, traced_share);
    const Extent traced{.width = size.width, .height = size.height};
    const auto noisy = [&](std::uint32_t frame) {
        std::mt19937 engine{frame};
        std::uniform_real_distribution<float> light{0.0F, 2.0F * level};
        return picture_of(device, traced, [&](std::uint32_t, std::uint32_t) {
            const auto drawn = light(engine);
            return Texel::of(drawn, drawn, drawn);
        });
    };
    const auto even = [&](float red, float green, float blue) { return picture_of(device, traced, [paint = Texel::of(red, green, blue)](std::uint32_t, std::uint32_t) { return paint; }); };
    const id<MTLTexture> depth = plane(device, traced, MTLPixelFormatR32Float, MTLStorageModeShared);
    const std::vector depths(traced.pixels(), level);
    [depth replaceRegion:MTLRegionMake2D(0U, 0U, traced.width, traced.height) mipmapLevel:0U withBytes:depths.data() bytesPerRow:traced.width * sizeof(float)];
    View view{
        .queue = [device newCommandQueue],
        .colors = {noisy(0U), noisy(1U)},
        .depth = depth,
        .motion = even(0, 0, 0),
        .albedo = even(level, level, level),
        .normal = even(0, 0, 1),
        .roughness = even(1, 0, 0),
        .enlarged = plane(device, extent, MTLPixelFormatRGBA16Float, MTLStorageModePrivate),
        .between = plane(device, extent, MTLPixelFormatRGBA16Float, MTLStorageModePrivate)
    };
    const auto opened = call<reconstruction_scaler_create>(device, std::out_ptr(view.scaler));
    return opened.transform([&] { return std::move(view); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw(View& view, bool interpolates, bool resets) -> std::expected<double, std::string> {
    @autoreleasepool {
        const reconstruction_guides guides{.diffuse_albedo = view.albedo, .specular_albedo = view.albedo, .normal = view.normal, .roughness = view.roughness};
        const reconstruction_interval interval{.seconds = 1.0F / 60.0F};
        const reconstruction_frame frame{
            .color = view.colors[resets ? 0U : view.drawn++ % view.colors.size()],
            .output = view.enlarged,
            .motion = view.motion,
            .depth = view.depth,
            .guides = &guides,
            .view = ahead,
            .reset = resets ? 1U : 0U
        };
        auto between = frame;
        between.color = view.enlarged;
        between.output = view.between;
        between.interval = &interval;
        const id<MTLCommandBuffer> commands = [view.queue commandBuffer];
        const auto encode = [&](const reconstruction_frame& stated) {
            return commands != nil ? call<reconstruction_scaler_encode>(view.scaler.get(), &stated, static_cast<id<NSObject>>(commands), static_cast<void**>(nullptr))
                                   : std::expected<void, std::string>{std::unexpect, "Cannot create a reconstruction command buffer"};
        };
        return encode(frame).and_then([&] { return interpolates ? encode(between) : std::expected<void, std::string>{}; }).and_then([&] -> std::expected<double, std::string> {
            [commands commit];
            [commands waitUntilCompleted];
            return commands.status == MTLCommandBufferStatusCompleted ? std::expected<double, std::string>{commands.GPUEndTime - commands.GPUStartTime}
                                                                      : std::unexpected{std::string{graphics::scheduling::text(commands.error.localizedDescription)}};
        });
    }
}

auto light_of(const View& view, id<MTLTexture> picture) -> std::expected<double, std::string> {
    const auto row = picture.width * sizeof(Texel);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> bytes = [picture.device newBufferWithLength:row * picture.height options:MTLResourceStorageModeShared];
    const id<MTLCommandBuffer> commands = [view.queue commandBuffer];
    const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
    const auto read = [&](id<MTLBuffer> _Nonnull destination) -> std::expected<double, std::string> {
        [encoder copyFromTexture:picture
                         sourceSlice:0U
                         sourceLevel:0U
                        sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                          sourceSize:MTLSizeMake(picture.width, picture.height, 1U)
                            toBuffer:destination
                   destinationOffset:0U
              destinationBytesPerRow:row
            destinationBytesPerImage:row * picture.height];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        const auto mean = [&] {
            const auto texels = test::metal::buffer_span<const Texel>(destination);
            const auto total = std::ranges::fold_left(texels | std::views::transform([](const Texel& texel) static { return static_cast<double>(texel.lanes[0]); }), 0.0, std::plus{});
            return total / static_cast<double>(texels.size());
        };
        return commands.status == MTLCommandBufferStatusCompleted ? std::expected<double, std::string>{mean()}
                                                                  : std::unexpected{std::string{graphics::scheduling::text(commands.error.localizedDescription)}};
    };
    return bytes != nil && encoder != nil ? read(bytes) : std::expected<double, std::string>{std::unexpect, "Cannot allocate the reconstruction readback"};
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto reconstruct(benchmark::State& state, bool interpolates) -> void {
    const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    auto prepared = device != nil ? view_of(device, extent_of(state)) : std::expected<View, std::string>{std::unexpect, "Cannot find a Metal device"};
    const auto measured = prepared.and_then([&](View& view) {
        return measure_gpu(state, [&] { return draw(view, interpolates, false); })
            .and_then([&] { return draw(view, interpolates, true); })
            .and_then([&](double) { return light_of(view, interpolates ? view.between : view.enlarged); })
            .transform([](double light) static { return std::abs(light - double{level}) < 0.1 * double{level}; });
    });
    verify(state, measured.value_or(false), measured.error_or("The view lost the light it was drawn with"));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    constexpr std::array frame{Extent{.width = 3840U, .height = 2160U}};
    sized(*benchmark::RegisterBenchmark("reconstruction/view/enlarged", reconstruct, false), frame);
    sized(*benchmark::RegisterBenchmark("reconstruction/view/interpolated", reconstruct, true), frame);
}

}
