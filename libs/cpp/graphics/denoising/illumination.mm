#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLTexture.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <algorithm>
#include <array>
#include <cfloat>
#include <cmath>
#include <memory>
#include <optional>
#include <ranges>
#include <tuple>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::Cause;
using graphics::denoising::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::filled;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float most_half = 65'504.0F;
constexpr float most_light = 255.0F;
constexpr float least_reflectance = 0x1p-10F;

static_assert(most_light * most_light < most_half);

constexpr MTLTextureSwizzleChannels depth_first{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleZero, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels normal_after{.red = MTLTextureSwizzleZero, .green = MTLTextureSwizzleRed, .blue = MTLTextureSwizzleGreen, .alpha = MTLTextureSwizzleBlue};
constexpr MTLTextureSwizzleChannels opaque{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleBlue, .alpha = MTLTextureSwizzleOne};
constexpr MTLTextureSwizzleChannels unweighted{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleBlue, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels white{.red = MTLTextureSwizzleOne, .green = MTLTextureSwizzleOne, .blue = MTLTextureSwizzleOne, .alpha = MTLTextureSwizzleOne};
constexpr MTLTextureSwizzleChannels black{};

// --- [TYPES] ---------------------------------------------------------------------------

struct Arithmetic {
    float left{1.0F};
    float right{1.0F};
    float least{-FLT_MAX};
    float most{FLT_MAX};
};

struct Units {
    float light;
    float depth;
};

struct Layer {
    MPSSVGFDenoiser* denoiser;
    id<MTLTexture> light;
    id<MTLTexture> albedo;
    id<MTLTexture> reflectance;
    id<MTLTexture> irradiance;
};

struct Sequence {
    MPSSVGF* svgf;
    MPSSVGFDefaultTextureAllocator* textures;
    std::array<MPSSVGFDenoiser*, 2> denoisers;
    std::array<id<MTLTexture>, 2> guides;
    std::optional<Units> units{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto texture = [](void* _Nullable handle) static { return (__bridge id<MTLTexture>)handle; };

auto viewed(id<MTLTexture> source, MTLTextureSwizzleChannels order) -> id<MTLTexture> {
    return [source newTextureViewWithPixelFormat:source.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0U, 1U) slices:NSMakeRange(0U, 1U) swizzle:order];
}

auto drawn(MPSSVGFDefaultTextureAllocator* textures, id<MTLTexture> like) -> id<MTLTexture> { return [textures textureWithPixelFormat:MTLPixelFormatRGBA16Float width:like.width height:like.height]; }

auto sequence(id<MTLDevice> device, id<MTLTexture> like) -> Sequence {
    MPSSVGF* const svgf = [[MPSSVGF alloc] initWithDevice:device];
    MPSSVGFDefaultTextureAllocator* const textures = [[MPSSVGFDefaultTextureAllocator alloc] initWithDevice:device];
    const auto denoiser = [&] { return [[MPSSVGFDenoiser alloc] initWithSVGF:svgf textureAllocator:textures]; };
    return {.svgf = svgf, .textures = textures, .denoisers = {denoiser(), denoiser()}, .guides = {drawn(textures, like), drawn(textures, like)}};
}

auto accepted(const metal_illumination_request& request) -> std::expected<void, Failure> {
    const auto& [diffuse, specular] = request.layers;
    const id<MTLTexture> output = texture(request.output);
    const std::array required{request.commands, diffuse.light, request.linear_depth, request.world_normal, request.output};
    const std::array read{diffuse.light, diffuse.albedo, specular.light, specular.albedo, request.linear_depth, request.world_normal, request.pixels_moved};
    const std::array weights{request.input_scale, request.depth_tolerance, request.normal_exponent, request.luminance_tolerance};
    const auto fits = [&](void* handle) { return handle == nullptr || (texture(handle).width == output.width && texture(handle).height == output.height); };
    const auto positive = [](float weight) static { return std::isfinite(weight) && weight > 0.0F; };
    return std::ranges::contains(required, nullptr)      ? failure(Cause::invalid, "missing commands, light, depth, normal or output")
           : !std::ranges::all_of(read, fits)            ? failure(Cause::invalid, "every texture takes the size of the output")
           : !std::ranges::all_of(weights, positive)     ? failure(Cause::invalid, "input scale, tolerances and normal exponent must be finite and positive")
           : !(std::abs(request.renewal - 0.5F) <= 0.5F) ? failure(Cause::invalid, "renewal lies outside 0 to 1")
           : request.rounds < metal_illumination_fewest_rounds || request.rounds > metal_illumination_most_rounds ? failure(Cause::invalid, "the filter takes 2 to 16 rounds")
                                                                                                                  : std::expected<void, Failure>{};
}

}

struct metal_illumination_filter {
    id<MTLDevice> _Nonnull device;
    MPSImageAdd* _Nonnull sum;
    MPSImageDivide* _Nonnull quotient;
    MPSImageMultiply* _Nonnull product;
    std::optional<Sequence> held{};

    explicit metal_illumination_filter(id<MTLDevice> _Nonnull owner)
        : device(owner), sum([[MPSImageAdd alloc] initWithDevice:owner]), quotient([[MPSImageDivide alloc] initWithDevice:owner]), product([[MPSImageMultiply alloc] initWithDevice:owner]) {}

    auto encode(const metal_illumination_request& request) -> std::expected<void, Failure> {
        const auto commands = (__bridge id<MTLCommandBuffer> _Nonnull)request.commands;
        const id<MTLTexture> output = texture(request.output);
        auto& [svgf, textures, denoisers, guides, units] = held && held->guides[0].width == output.width && held->guides[0].height == output.height ? *held : held.emplace(sequence(device, output));
        const auto layer = [&](const metal_light_layer& given, MPSSVGFDenoiser* denoiser) {
            const auto prepared = [&](id<MTLTexture> light) {
                return Layer{
                    .denoiser = denoiser,
                    .light = light,
                    .albedo = given.albedo != nullptr ? texture(given.albedo) : nil,
                    .reflectance = given.albedo != nullptr ? drawn(textures, output) : viewed(light, white),
                    .irradiance = drawn(textures, output)
                };
            };
            return given.light != nullptr ? std::optional{prepared(texture(given.light))} : std::nullopt;
        };
        const std::array layers{layer(request.layers[0], denoisers[0]), layer(request.layers[1], denoisers[1])};
        const id<MTLTexture> depth = viewed(texture(request.linear_depth), depth_first);
        const id<MTLTexture> normal = viewed(texture(request.world_normal), normal_after);
        const id<MTLTexture> base = viewed(layers[0]->irradiance, opaque);
        const id<MTLTexture> added = layers[1] ? viewed(layers[1]->irradiance, unweighted) : viewed(guides[0], black);
        const auto combine = [&](MPSImageArithmetic* kernel, id<MTLTexture> left, id<MTLTexture> right, id<MTLTexture> target, Arithmetic arithmetic) {
            kernel.primaryScale = arithmetic.left;
            kernel.secondaryScale = arithmetic.right;
            kernel.minimumValue = arithmetic.least;
            kernel.maximumValue = arithmetic.most;
            [kernel encodeToCommandBuffer:commands
                           primaryTexture:static_cast<id<MTLTexture> _Nonnull>(left)
                         secondaryTexture:static_cast<id<MTLTexture> _Nonnull>(right)
                       destinationTexture:static_cast<id<MTLTexture> _Nonnull>(target)];
        };
        const auto filtered = [&] -> std::expected<void, Failure> {
            const bool restarts = !units || request.renewal >= 1.0F;
            const auto [light_unit, depth_unit] = restarts ? units.emplace(request.input_scale, 1.0F / request.depth_tolerance) : *units;
            std::ranges::for_each(std::views::zip(layers, denoisers) | std::views::filter([&](const auto& pair) { return restarts || !std::get<0>(pair); }),
                [](const auto& pair) static { [std::get<1>(pair) clearTemporalHistory]; });
            svgf.temporalWeighting = request.renewal > 0.0F ? MPSTemporalWeightingExponentialMovingAverage : MPSTemporalWeightingAverage;
            svgf.temporalReprojectionBlendFactor = request.renewal;
            svgf.depthWeight = request.depth_tolerance * depth_unit;
            svgf.normalWeight = request.normal_exponent;
            svgf.luminanceWeight = request.luminance_tolerance;
            combine(sum, normal, depth, guides[0], {.right = depth_unit, .most = most_half});
            const auto lent = [](const Layer& lit) static { return lit.albedo != nil ? std::optional{lit.reflectance} : std::nullopt; };
            std::ranges::for_each(layers | std::views::join, [&](const Layer& lit) {
                std::ranges::for_each(filled(lit.albedo), [&](id<MTLTexture> albedo) { combine(sum, albedo, albedo, lit.reflectance, {.right = 0.0F, .least = least_reflectance}); });
                combine(quotient, lit.light, lit.reflectance, lit.irradiance, {.left = light_unit, .least = 0.0F, .most = most_light});
                lit.denoiser.bilateralFilterIterations = request.rounds;
                const id<MTLTexture> smooth = [lit.denoiser encodeToCommandBuffer:commands
                                                                    sourceTexture:lit.irradiance
                                                              motionVectorTexture:texture(request.pixels_moved)
                                                               depthNormalTexture:guides[0]
                                                       previousDepthNormalTexture:guides[restarts ? 0U : 1U]];
                combine(product, smooth, lit.reflectance, lit.irradiance, {.left = 1.0F / light_unit});
                [textures returnTexture:smooth];
                std::ranges::for_each(lent(lit), [&](id<MTLTexture> reflectance) { [textures returnTexture:reflectance]; });
            });
            combine(sum, base, added, output, {});
            std::ranges::for_each(layers | std::views::join, [&](const Layer& lit) { [textures returnTexture:lit.irradiance]; });
            std::ranges::swap(guides[0], guides[1]);
            return {};
        };
        const bool allocated = std::ranges::none_of(std::array{guides[0], guides[1], depth, normal, base, added}, [](id<MTLTexture> made) static { return made == nil; })
                               && std::ranges::all_of(layers | std::views::join, [](const Layer& lit) static { return lit.reflectance != nil && lit.irradiance != nil; });
        return allocated ? filtered() : failure(Cause::out_of_memory, "Metal could not allocate a texture for the light filter");
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" metal_illumination_filter* _Nullable metal_illumination_filter_create(void* _Nullable device, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::made(graphics::scheduling::target_of(error), [&] -> std::expected<metal_illumination_filter*, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        return gpu != nil && MPSSupportsMTLDevice(gpu) ? std::expected<metal_illumination_filter*, Failure>{std::make_unique<metal_illumination_filter>(gpu).release()}
                                                       : failure(Cause::unsupported, "Metal Performance Shaders filter no light on this device");
    });
}

extern "C" void metal_illumination_filter_destroy(metal_illumination_filter* _Nullable filter) noexcept { const std::unique_ptr<metal_illumination_filter> owned{filter}; }

extern "C" metal_status metal_illumination_filter_encode(
    metal_illumination_filter* _Nullable filter, const metal_illumination_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::answered(graphics::scheduling::target_of(error), [&] -> std::expected<void, Failure> {
        return filter == nullptr || request == nullptr ? failure(Cause::invalid, "missing filter or request") : accepted(*request).and_then([&] { return filter->encode(*request); });
    });
}
