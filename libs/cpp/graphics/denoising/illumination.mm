#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLTexture.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <algorithm>
#include <array>
#include <cfloat>
#include <cstddef>
#include <memory>
#include <optional>
#include <ranges>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/errors.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

using graphics::denoising::Cause;
using graphics::denoising::Outcome;
using graphics::scheduling::failure;

struct Arithmetic {
    float primary{1.0F};
    float secondary{};
    float bias{};
    float least{-FLT_MAX};

    template <typename Kernel>
    auto kernel(id<MTLDevice> device) const -> Kernel* _Nonnull {
        Kernel* const made = [[Kernel alloc] initWithDevice:device];
        made.primaryScale = primary;
        made.secondaryScale = secondary;
        made.bias = bias;
        made.minimumValue = least;
        return made;
    }
};

struct Lit {
    id<MTLTexture> light;
    id<MTLTexture> albedo;
    id<MTLTexture> reflectance;
    id<MTLTexture> irradiance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texture(void* handle) -> id<MTLTexture> { return (__bridge id<MTLTexture>)handle; }

auto channels(id<MTLTexture> source, MTLTextureSwizzleChannels order) -> id<MTLTexture> {
    return [source newTextureViewWithPixelFormat:source.pixelFormat textureType:source.textureType levels:NSMakeRange(0U, 1U) slices:NSMakeRange(0U, 1U) swizzle:order];
}

auto surface(id<MTLDevice> device, id<MTLTexture> like) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:like.width height:like.height mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    descriptor.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:descriptor];
}

}

struct metal_illumination_filter {
    id<MTLDevice> _Nonnull device;
    MPSSVGFDenoiser* _Nonnull denoiser{[[MPSSVGFDenoiser alloc] initWithDevice:device]};
    MPSImageAdd* _Nonnull sum{Arithmetic{.secondary = 1.0F}.kernel<MPSImageAdd>(device)};
    MPSImageAdd* _Nonnull copy{Arithmetic{}.kernel<MPSImageAdd>(device)};
    MPSImageAdd* _Nonnull white{Arithmetic{.primary = 0.0F, .bias = 1.0F}.kernel<MPSImageAdd>(device)};
    MPSImageAdd* _Nonnull lifted{Arithmetic{.least = 0x1p-10F}.kernel<MPSImageAdd>(device)};
    MPSImageDivide* _Nonnull quotient{Arithmetic{.secondary = 1.0F}.kernel<MPSImageDivide>(device)};
    MPSImageMultiply* _Nonnull product{Arithmetic{.secondary = 1.0F}.kernel<MPSImageMultiply>(device)};
    id<MTLTexture> _Nullable previous{};

    auto encode(const metal_illumination_request& request) -> Outcome<> {
        const auto commands = (__bridge id<MTLCommandBuffer>)request.commands;
        const id<MTLTexture> first = texture(request.layers[0].light);
        const id<MTLTexture> depth = channels(texture(request.linear_depth), MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleZero));
        const id<MTLTexture> normal = channels(texture(request.normal), MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue));
        const id<MTLTexture> seen = surface(device, first);
        const auto layer = [&](const metal_light_layer& held) {
            const bool present = held.light != nullptr;
            return Lit{.light = texture(held.light), .albedo = texture(held.albedo), .reflectance = present ? surface(device, first) : nil, .irradiance = present ? surface(device, first) : nil};
        };
        const std::array layers{layer(request.layers[0]), layer(request.layers[1])};
        const auto combine = [&](MPSImageArithmetic* kernel, id<MTLTexture> left, id<MTLTexture> right, id<MTLTexture> target) {
            [kernel encodeToCommandBuffer:commands primaryTexture:left secondaryTexture:right destinationTexture:target];
        };
        const bool paired = layers[1].light != nil;
        const auto each_layer = [&](auto step) { std::ranges::for_each(std::views::indices(paired ? 2UZ : 1UZ), step); };
        const auto complete = [](const Lit& held) static { return held.light == nil || (held.reflectance != nil && held.irradiance != nil); };
        const auto filtered = [&] -> Outcome<> {
            const bool resized = previous != nil && (previous.width != seen.width || previous.height != seen.height);
            const bool anew = resized || request.reset != 0U;
            id<MTLTexture> diffuse = nil;
            id<MTLTexture> specular = nil;
            resized ? [denoiser releaseTemporaryTextures] : anew ? [denoiser clearTemporalHistory] : void();
            denoiser.bilateralFilterIterations = request.rounds;
            denoiser.svgf.temporalWeighting = request.renewal > 0.0F ? MPSTemporalWeightingExponentialMovingAverage : MPSTemporalWeightingAverage;
            denoiser.svgf.temporalReprojectionBlendFactor = request.renewal;
            combine(sum, depth, normal, seen);
            each_layer([&](std::size_t index) {
                const auto& held = layers[index];
                combine(held.albedo != nil ? lifted : white, held.albedo != nil ? held.albedo : normal, normal, held.reflectance);
                combine(quotient, held.light, held.reflectance, held.irradiance);
            });
            [denoiser encodeToCommandBuffer:commands
                              sourceTexture:layers[0].irradiance
                         destinationTexture:&diffuse
                             sourceTexture2:layers[1].irradiance
                        destinationTexture2:paired ? &specular : nullptr
                        motionVectorTexture:texture(request.pixels_moved)
                         depthNormalTexture:seen
                 previousDepthNormalTexture:anew ? nil : previous];
            const std::array smooth{diffuse, specular};
            each_layer([&](std::size_t index) { combine(product, smooth[index], layers[index].reflectance, layers[index].irradiance); });
            combine(paired ? sum : copy, layers[0].irradiance, layers[paired ? 1UZ : 0UZ].irradiance, texture(request.output));
            previous = seen;
            return {};
        };
        return depth != nil && normal != nil && seen != nil && std::ranges::all_of(layers, complete)
                   ? filtered()
                   : failure(Cause::out_of_memory, "Metal could not allocate a texture for the light filter");
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" metal_illumination_filter* _Nullable metal_illumination_filter_create(void* _Nullable device, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::made(error, [&] -> Outcome<metal_illumination_filter*> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        return gpu != nil && MPSSupportsMTLDevice(gpu) ? Outcome<metal_illumination_filter*>{std::make_unique<metal_illumination_filter>(gpu).release()}
                                                       : failure(Cause::unsupported, "Metal Performance Shaders filter no light on this device");
    });
}

extern "C" void metal_illumination_filter_destroy(metal_illumination_filter* _Nullable filter) noexcept { const std::unique_ptr<metal_illumination_filter> owned{filter}; }

extern "C" metal_status metal_illumination_filter_encode(
    metal_illumination_filter* _Nullable filter, const metal_illumination_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::answered(error, [&] -> Outcome<> {
        const bool whole = filter != nullptr && request != nullptr && request->commands != nullptr && request->layers[0].light != nullptr && request->linear_depth != nullptr && request->normal != nullptr
                           && request->output != nullptr;
        return !whole ? failure(Cause::invalid, "missing filter, commands, light, depth, normal or output")
               : !(request->renewal >= 0.0F && request->renewal <= 1.0F) ? failure(Cause::invalid, "the share of the new frame lies outside 0 to 1")
               : request->rounds == 0U || request->rounds > metal_illumination_most_rounds ? failure(Cause::invalid, "the filter takes 1 to 16 rounds")
                                                                                          : filter->encode(*request);
    });
}
