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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto submit(id<MTLCommandBuffer> commands) -> std::expected<double, std::string> {
    [commands commit];
    [commands waitUntilCompleted];
    return commands.status == MTLCommandBufferStatusCompleted ? std::expected<double, std::string>{commands.GPUEndTime - commands.GPUStartTime}
                                                              : std::unexpected{std::string{graphics::scheduling::text(commands.error.localizedDescription)}};
}

auto light_of(id<MTLCommandQueue> queue, id<MTLTexture> picture) -> std::expected<double, std::string> {
    const auto row = picture.width * sizeof(Texel);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> bytes = [picture.device newBufferWithLength:row * picture.height options:MTLResourceStorageModeShared];
    const id<MTLCommandBuffer> commands = [queue commandBuffer];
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
        return submit(commands).transform([&](double) {
            const auto texels = test::metal::buffer_span<const Texel>(destination);
            return std::ranges::fold_left(texels, 0.0, [](double sum, const Texel& texel) static { return sum + static_cast<double>(texel.lanes[0]); }) / static_cast<double>(texels.size());
        });
    };
    return bytes != nil && encoder != nil ? read(bytes) : std::expected<double, std::string>{std::unexpect, "Cannot allocate the reconstruction readback"};
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto measure_view(benchmark::State& state, id<MTLDevice> device, bool interpolates) -> std::expected<bool, std::string> {
    const auto extent = extent_of(state);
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
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> depth = traced.texture(device, MTLPixelFormatR32Float);
    test::metal::write_texels(depth, std::vector(traced.pixels(), level));
    const auto output = [&] { return extent.texture(device, MTLPixelFormatRGBA16Float, MTLStorageModePrivate); };
    const id<MTLCommandQueue> queue = [device newCommandQueue];
    const std::array<id<MTLTexture>, 2> colors{noisy(0U), noisy(1U)};
    const std::array<id<MTLTexture>, 5> planes{even(0, 0, 0), even(level, level, level), even(0, 0, 1), even(1, 0, 0), output()};
    const auto& [motion, albedo, normal, roughness, enlarged] = planes;
    const id<MTLTexture> shown = interpolates ? output() : enlarged;
    const auto made = [](id<MTLTexture> texture) static { return texture != nil; };
    const bool ready = queue != nil && depth != nil && shown != nil && std::ranges::all_of(colors, made) && std::ranges::all_of(planes, made);
    std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler{};
    const reconstruction_guides guides{.diffuse_albedo = albedo, .specular_albedo = albedo, .normal = normal, .roughness = roughness};
    const reconstruction_interval interval{.seconds = 1.0F / 60.0F};
    const auto draw = [&](id<MTLTexture> color, bool reset) -> std::expected<double, std::string> {
        @autoreleasepool {
            const id<MTLCommandBuffer> commands = [queue commandBuffer];
            const reconstruction_frame frame{.color = color, .output = enlarged, .motion = motion, .depth = depth, .guides = &guides, .view = ahead, .reset = reset};
            const auto encode = [&](const reconstruction_frame& stated) {
                return call<reconstruction_scaler_encode>(scaler.get(), &stated, static_cast<id<NSObject>>(commands), static_cast<void**>(nullptr));
            };
            const auto interpolate = [&] {
                auto between = frame;
                between.color = enlarged;
                between.output = shown;
                between.interval = &interval;
                return encode(between);
            };
            const auto written = commands != nil ? encode(frame) : std::expected<void, std::string>{std::unexpect, "Cannot create a reconstruction command buffer"};
            return written.and_then([&] { return interpolates ? interpolate() : std::expected<void, std::string>{}; }).and_then([&] { return submit(commands); });
        }
    };
    std::size_t drawn{};
    const auto opened = ready ? call<reconstruction_scaler_create>(device, std::out_ptr(scaler)) : std::expected<void, std::string>{std::unexpect, "Cannot allocate reconstruction resources"};
    return opened.and_then([&] { return measure_gpu(state, device, [&] { return draw(colors[drawn++ % colors.size()], false); }); })
        .and_then([&] { return draw(colors.front(), true); })
        .and_then([&](double) { return light_of(queue, shown); })
        .transform([](double light) static { return std::abs(light - double{level}) < 0.1 * double{level}; });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto reconstruct(benchmark::State& state, bool interpolates) -> void {
    @autoreleasepool {
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const auto measured = device != nil ? measure_view(state, device, interpolates) : std::expected<bool, std::string>{std::unexpect, "Cannot find a Metal device"};
        verify(state, measured.value_or(false), measured.error_or("The view lost the light it was drawn with"));
    }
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
