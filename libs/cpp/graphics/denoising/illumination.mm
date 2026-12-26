#import <Foundation/NSArray.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLEvent.h>
#import <Metal/MTLTexture.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <objc/runtime.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cfloat>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <tuple>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/status.hpp"

namespace {

using graphics::denoising::Cause;
using graphics::denoising::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::filled;
using graphics::scheduling::valid;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float max_half_value = 65'504.0F;
constexpr float max_irradiance = 255.0F;
constexpr float min_reflectance = 0x1p-10F;

static_assert(max_irradiance * max_irradiance < max_half_value);

constexpr MTLTextureSwizzleChannels depth_red{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleZero, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels normal_gba{.red = MTLTextureSwizzleZero, .green = MTLTextureSwizzleRed, .blue = MTLTextureSwizzleGreen, .alpha = MTLTextureSwizzleBlue};
constexpr MTLTextureSwizzleChannels opaque{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleBlue, .alpha = MTLTextureSwizzleOne};
constexpr MTLTextureSwizzleChannels unweighted{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleBlue, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels white{.red = MTLTextureSwizzleOne, .green = MTLTextureSwizzleOne, .blue = MTLTextureSwizzleOne, .alpha = MTLTextureSwizzleOne};
constexpr MTLTextureSwizzleChannels black{};

// --- [TYPES] ---------------------------------------------------------------------------

struct Arithmetic_parameters {
    float left{1.0F};
    float right{1.0F};
    float least{-FLT_MAX};
    float most{FLT_MAX};
};

struct Irradiance_layer {
    id<MTLTexture> light;
    id<MTLTexture> albedo;
    id<MTLTexture> reflectance;
    id<MTLTexture> irradiance;
};

struct Temporal_history {
    MPSSVGFDenoiser* denoiser;
    std::array<id<MTLTexture>, 2> guides;
    id<MTLCommandQueue> queue;
    id<MTLSharedEvent> finished;
    __weak id<MTLCommandBuffer> last{};
    std::uint64_t frame{};
    float irradiance_scale;
    float depth_scale;
    std::array<bool, 3> layers;

    auto can_reproject(id<MTLCommandBuffer> commands, id<MTLTexture> output) const -> bool {
        const id<MTLCommandBuffer> prior = last;
        const auto status = prior.status;
        const bool ordered = prior == commands || status == MTLCommandBufferStatusCompleted || (status >= MTLCommandBufferStatusEnqueued && commands.status == MTLCommandBufferStatusNotEnqueued);
        const bool intact = prior != nil ? status != MTLCommandBufferStatusError && ordered : finished.signaledValue >= frame;
        return intact && queue == commands.commandQueue && guides[0].width == output.width && guides[0].height == output.height;
    }
};

}

struct metal_illumination_filter {
    id<MTLDevice> _Nonnull device;
    MPSImageAdd* _Nonnull sum;
    MPSImageDivide* _Nonnull quotient;
    MPSImageMultiply* _Nonnull product;
    std::optional<Temporal_history> previous{};
    std::atomic_flag encoding{};

    explicit metal_illumination_filter(id<MTLDevice> _Nonnull owner)
        : device(owner), sum([[MPSImageAdd alloc] initWithDevice:owner]), quotient([[MPSImageDivide alloc] initWithDevice:owner]), product([[MPSImageMultiply alloc] initWithDevice:owner]) {}

    auto encode(const metal_illumination_request& request, id<MTLCommandBuffer> commands) -> std::expected<void, Failure>;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXTURE_VIEWS]

constexpr auto texture = [](void* _Nullable handle) static { return (__bridge id<MTLTexture>)handle; };

auto swizzle_texture(id<MTLTexture> source, MTLTextureSwizzleChannels order) -> id<MTLTexture> {
    return [source newTextureViewWithPixelFormat:source.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0U, 1U) slices:NSMakeRange(0U, 1U) swizzle:order];
}

auto allocate_texture(id<MPSSVGFTextureAllocator> textures, id<MTLTexture> like) -> id<MTLTexture> {
    return [textures textureWithPixelFormat:MTLPixelFormatRGBA16Float width:like.width height:like.height];
}

// --- [TEMPORAL_HISTORY]

auto create_history(id<MTLCommandQueue> queue, id<MTLTexture> like, const metal_illumination_request& request, std::array<bool, 3> layers) -> Temporal_history {
    MPSSVGFDenoiser* const denoiser = [[MPSSVGFDenoiser alloc] initWithDevice:queue.device];
    const auto textures = denoiser.textureAllocator;
    return {
        .denoiser = denoiser,
        .guides = {allocate_texture(textures, like), allocate_texture(textures, like)},
        .queue = queue,
        .finished = [queue.device newSharedEvent],
        .irradiance_scale = request.input_scale,
        .depth_scale = 1.0F / request.depth_tolerance,
        .layers = layers
    };
}

// --- [REQUEST_DECODING]

auto validate_request(const metal_illumination_request& request, id<MTLDevice> device) -> std::expected<void, Failure> {
    const auto& [diffuse, specular] = request.layers;
    const id<MTLTexture> output = texture(request.output);
    const std::array required{diffuse.light, request.linear_depth, request.world_normal, request.output};
    const std::array read{diffuse.light, diffuse.albedo, specular.light, specular.albedo, request.linear_depth, request.world_normal, request.pixels_moved};
    const std::array weights{request.input_scale, request.depth_tolerance, request.normal_exponent, request.luminance_tolerance};
    const auto fits = [&](void* handle) { return handle == nullptr || (texture(handle).device == device && texture(handle).width == output.width && texture(handle).height == output.height); };
    const auto positive = [](float weight) static { return std::isfinite(weight) && weight > 0.0F; };
    return valid(
        {{.holds = !std::ranges::contains(required, nullptr), .reason = "missing light, depth, normal or output"},
            {.holds = output.device == device && std::ranges::all_of(read, fits), .reason = "illumination textures must share one device and extent"},
            {.holds = std::ranges::all_of(weights, positive) && std::isfinite(1.0F / request.depth_tolerance) && std::isfinite(1.0F / request.input_scale),
                .reason = "input scale, tolerances and normal exponent must be finite and positive"},
            {.holds = std::abs(request.renewal - 0.5F) <= 0.5F, .reason = "renewal lies outside 0 to 1"},
            {.holds = request.rounds >= metal_illumination_fewest_rounds && request.rounds <= metal_illumination_most_rounds, .reason = "the filter takes 2 to 16 rounds"}});
}

// --- [COMMAND_BUFFER_RESOURCES]

auto retain_with_commands(id<MTLCommandBuffer> commands) -> NSMutableArray* _Nullable {
    static constexpr std::byte key{};
    const auto attach = [&] {
        NSMutableArray* const held = [NSMutableArray new];
        @synchronized(commands) {
            NSMutableArray* const before = objc_getAssociatedObject(commands, &key);
            NSMutableArray* const work = before != nil ? before : [NSMutableArray new];
            [work addObject:held];
            objc_setAssociatedObject(commands, &key, work, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return held;
    };
    return commands.retainedReferences ? nil : attach();
}

}

// --- [IRRADIANCE_FILTERING]

auto metal_illumination_filter::encode(const metal_illumination_request& request, id<MTLCommandBuffer> commands) -> std::expected<void, Failure> {
    const id<MTLTexture> output = texture(request.output);
    const std::array layout{request.layers[0].albedo != nullptr, request.layers[1].light != nullptr, request.layers[1].albedo != nullptr};
    const bool continuing =
        previous && previous->can_reproject(commands, output) && request.renewal < 1.0F && previous->layers == layout && !std::islessgreater(previous->irradiance_scale, request.input_scale);
    auto& history = continuing ? *previous : previous.emplace(create_history(commands.commandQueue, output, request, layout));
    auto& guides = history.guides;
    const auto denoiser = history.denoiser;
    const auto svgf = denoiser.svgf;
    const auto textures = denoiser.textureAllocator;
    const auto layer = [&](const metal_light_layer& given) {
        const auto prepared = [&](id<MTLTexture> light) {
            return Irradiance_layer{
                .light = light,
                .albedo = given.albedo != nullptr ? texture(given.albedo) : nil,
                .reflectance = given.albedo != nullptr ? allocate_texture(textures, output) : swizzle_texture(light, white),
                .irradiance = allocate_texture(textures, output)
            };
        };
        return given.light != nullptr ? std::optional{prepared(texture(given.light))} : std::nullopt;
    };
    const std::array layers{layer(request.layers[0]), layer(request.layers[1])};
    const id<MTLTexture> depth = swizzle_texture(texture(request.linear_depth), depth_red);
    const id<MTLTexture> normal = swizzle_texture(texture(request.world_normal), normal_gba);
    const id<MTLTexture> base = swizzle_texture(layers[0]->irradiance, opaque);
    const id<MTLTexture> added = layers[1] ? swizzle_texture(layers[1]->irradiance, unweighted) : swizzle_texture(guides[0], black);
    const auto combine = [&](MPSImageArithmetic* kernel, id<MTLTexture> left, id<MTLTexture> right, id<MTLTexture> target, Arithmetic_parameters arithmetic) {
        kernel.primaryScale = arithmetic.left;
        kernel.secondaryScale = arithmetic.right;
        kernel.minimumValue = arithmetic.least;
        kernel.maximumValue = arithmetic.most;
        [kernel encodeToCommandBuffer:commands primaryTexture:left secondaryTexture:right destinationTexture:target];
    };
    const auto filtered = [&] -> std::expected<void, Failure> {
        NSMutableArray* const retained = retain_with_commands(commands);
        const auto keep = [&](id _Nullable object) { std::ranges::for_each(filled(object), [&](id resource) { [retained addObject:resource]; }); };
        std::ranges::for_each(std::array<id, 11>{denoiser, history.finished, guides[0], guides[1], normal, depth, base, added, output, texture(request.pixels_moved), textures}, keep);
        const auto irradiance_scale = history.irradiance_scale;
        const auto depth_scale = history.depth_scale;
        svgf.temporalWeighting = request.renewal > 0.0F ? MPSTemporalWeightingExponentialMovingAverage : MPSTemporalWeightingAverage;
        svgf.temporalReprojectionBlendFactor = request.renewal;
        svgf.depthWeight = request.depth_tolerance * depth_scale;
        svgf.normalWeight = request.normal_exponent;
        svgf.luminanceWeight = request.luminance_tolerance;
        combine(sum, normal, depth, guides[0], {.right = depth_scale, .most = max_half_value});
        const auto pooled_reflectance = [](const Irradiance_layer& lit) static { return lit.albedo != nil ? std::optional{lit.reflectance} : std::nullopt; };
        std::ranges::for_each(layers | std::views::join, [&](const Irradiance_layer& lit) {
            std::ranges::for_each(std::array{lit.light, lit.albedo, lit.reflectance, lit.irradiance}, keep);
            std::ranges::for_each(filled(lit.albedo), [&](id<MTLTexture> albedo) { combine(sum, albedo, albedo, lit.reflectance, {.right = 0.0F, .least = min_reflectance}); });
            combine(quotient, lit.light, lit.reflectance, lit.irradiance, {.left = irradiance_scale, .least = 0.0F, .most = max_irradiance});
        });
        id<MTLTexture> __autoreleasing filtered_diffuse = nil;
        id<MTLTexture> __autoreleasing filtered_specular = nil;
        denoiser.bilateralFilterIterations = request.rounds;
        [denoiser encodeToCommandBuffer:commands
                          sourceTexture:layers[0]->irradiance
                     destinationTexture:&filtered_diffuse
                         sourceTexture2:(layers[1] ? layers[1]->irradiance : nil)destinationTexture2:(layers[1] ? &filtered_specular : nullptr)motionVectorTexture:texture(request.pixels_moved)
                     depthNormalTexture:guides[0]
             previousDepthNormalTexture:(continuing ? guides[1] : nil)];
        const std::array<id<MTLTexture>, 2> filtered_layers{filtered_diffuse, filtered_specular};
        const auto restore = [&] -> std::expected<void, Failure> {
            std::ranges::for_each(std::views::zip(layers | std::views::join, filtered_layers), [&](const auto& pair) {
                const auto& [lit, image] = pair;
                keep(image);
                combine(product, image, lit.reflectance, lit.irradiance, {.left = 1.0F / irradiance_scale});
                [textures returnTexture:image];
                std::ranges::for_each(pooled_reflectance(lit), [&](id<MTLTexture> reflectance) { [textures returnTexture:reflectance]; });
            });
            combine(sum, base, added, output, {});
            std::ranges::for_each(layers | std::views::join, [&](const Irradiance_layer& lit) { [textures returnTexture:lit.irradiance]; });
            std::ranges::swap(guides[0], guides[1]);
            history.last = commands;
            [commands encodeSignalEvent:history.finished value:++history.frame];
            return {};
        };
        return filtered_diffuse != nil && (!layers[1] || filtered_specular != nil) ? restore() : failure(Cause::out_of_memory, "Metal could not allocate the filtered light");
    };
    const bool allocated = history.finished != nil && guides[0] != nil && guides[1] != nil && depth != nil && normal != nil && base != nil && added != nil
                           && std::ranges::all_of(layers | std::views::join, [](const Irradiance_layer& lit) static { return lit.reflectance != nil && lit.irradiance != nil; });
    return (allocated ? graphics::scheduling::contain(filtered) : failure(Cause::out_of_memory, "Metal could not allocate a texture for the light filter")).transform_error([&](Failure cause) {
        previous.reset();
        return cause;
    });
}

// --- [FILTER_INTERFACE]

extern "C" metal_illumination_filter* _Nullable metal_illumination_filter_create(void* _Nullable device, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::return_handle(graphics::scheduling::target_of(error), [&] -> std::expected<metal_illumination_filter*, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        return gpu != nil && MPSSupportsMTLDevice(gpu) ? std::expected<metal_illumination_filter*, Failure>{std::make_unique<metal_illumination_filter>(gpu).release()}
                                                       : failure(Cause::unsupported, "Metal Performance Shaders filter no light on this device");
    });
}

extern "C" void metal_illumination_filter_destroy(metal_illumination_filter* _Nullable filter) noexcept { const std::unique_ptr<metal_illumination_filter> owned{filter}; }

extern "C" metal_status metal_illumination_filter_encode(
    metal_illumination_filter* _Nullable filter, const metal_illumination_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::report_status(graphics::scheduling::target_of(error), [&] -> std::expected<void, Failure> {
        const auto encode = [&](id<MTLCommandBuffer> commands) {
            return valid({{.holds = commands.device == filter->device, .reason = "illumination command buffer and filter must share a device"},
                             {.holds = commands.status <= MTLCommandBufferStatusEnqueued, .reason = "illumination requires a command buffer still open for encoding"}})
                .and_then([&] { return validate_request(*request, filter->device); })
                .and_then([&] { return graphics::scheduling::exclusive(filter->encoding, [&] { return filter->encode(*request, commands); }); });
        };
        return filter == nullptr || request == nullptr ? failure(Cause::invalid, "missing filter or request")
                                                       : graphics::scheduling::required((__bridge id<MTLCommandBuffer>)request->commands, nil, "missing commands", Cause::invalid).and_then(encode);
    });
}
