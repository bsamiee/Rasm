#import <Foundation/NSArray.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLRenderCommandEncoder.h>
#import <Metal/MTLRenderPass.h>
#import <Metal/MTLTexture.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <objc/runtime.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/reconstruction/denoising/denoiser.h"
#include "graphics/reconstruction/denoising/status.hpp"

namespace {

using graphics::denoising::Cause;
using graphics::denoising::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::filled;
using graphics::scheduling::target_of;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float max_half_value = 65'504.0F;
constexpr float max_irradiance = 255.0F;
constexpr float min_reflectance = 0x1p-10F;

static_assert(max_irradiance * max_irradiance < max_half_value);

constexpr MTLTextureSwizzleChannels depth_red{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleZero, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels normal_gba{.red = MTLTextureSwizzleZero, .green = MTLTextureSwizzleRed, .blue = MTLTextureSwizzleGreen, .alpha = MTLTextureSwizzleBlue};
constexpr MTLTextureSwizzleChannels unweighted{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleBlue, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels opaque_black{.red = MTLTextureSwizzleZero, .green = MTLTextureSwizzleZero, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleOne};

// --- [TYPES] ---------------------------------------------------------------------------

struct Arithmetic_parameters {
    float left{1.0F};
    float right{1.0F};
    float least{-FLT_MAX};
    float most{FLT_MAX};
};

template <typename Layer>
struct Light_layers {
    Layer diffuse;
    std::optional<Layer> specular;

    auto all() const& [[clang::lifetimebound]] { return std::views::concat(std::span{&diffuse, 1UZ}, std::ranges::ref_view{specular}); }

    template <typename Project>
    auto transform(Project project) const -> Light_layers<std::invoke_result_t<Project&, const Layer&>> {
        return {.diffuse = project(diffuse), .specular = specular.transform(project)};
    }

    auto operator==(const Light_layers&) const noexcept -> bool = default;
};

struct Light_layer {
    id<MTLTexture> _Nonnull light;
    id<MTLTexture> _Nullable albedo;
};

struct Illumination {
    id<MTLCommandBuffer> _Nonnull commands;
    Light_layers<Light_layer> layers;
    id<MTLTexture> _Nonnull linear_depth;
    id<MTLTexture> _Nonnull world_normal;
    id<MTLTexture> _Nullable pixels_moved;
    id<MTLTexture> _Nonnull output;
    float input_scale;
    float depth_tolerance;
    float normal_exponent;
    float luminance_tolerance;
    float renewal;
    std::uint32_t rounds;
};

struct Light_textures {
    id<MTLTexture> diffuse;
    id<MTLTexture> specular;

    auto present(bool paired) const -> bool { return diffuse != nil && (!paired || specular != nil); }
};

struct Illumination_frame {
    id<MTLTexture> guide;
    id<MTLTexture> count;
    Light_textures moments;
};

struct Temporal_history {
    std::array<Illumination_frame, 2> frames;
    Light_textures accumulated;
    std::array<Light_textures, 2> scratch;
    Light_textures reflectance;
    id<MTLCommandQueue> queue;
    std::vector<id<MTLCommandBuffer>> pending{};
    float irradiance_scale{};
    float depth_scale{};
    Light_layers<bool> albedos;

    auto can_reproject(id<MTLCommandBuffer> commands, id<MTLTexture> output) -> bool {
        std::erase_if(pending, [commands](id<MTLCommandBuffer> prior) { return prior == commands || prior.status == MTLCommandBufferStatusCompleted; });
        const auto ordered = [&](id<MTLCommandBuffer> prior) {
            const auto status = prior.status;
            return status != MTLCommandBufferStatusError
                   && (status == MTLCommandBufferStatusCompleted || (status >= MTLCommandBufferStatusEnqueued && commands.status == MTLCommandBufferStatusNotEnqueued));
        };
        return queue == commands.commandQueue && frames[0].guide.width == output.width && frames[0].guide.height == output.height && std::ranges::all_of(pending, ordered);
    }

    static auto attach(id<MTLCommandBuffer> commands, NSArray* retained) -> void {
        std::ranges::for_each(filled(retained), [&](NSArray* resources) { objc_setAssociatedObject(commands, (__bridge const void*)resources, resources, OBJC_ASSOCIATION_RETAIN_NONATOMIC); });
    }
};

}

struct metal_illumination_filter {
    id<MTLDevice> _Nonnull device;
    MPSSVGF* _Nonnull svgf;
    MPSImageAdd* _Nonnull sum;
    MPSImageDivide* _Nonnull quotient;
    MPSImageMultiply* _Nonnull product;
    std::optional<Temporal_history> previous{};
    std::atomic_flag encoding{};

    explicit metal_illumination_filter(id<MTLDevice> _Nonnull owner)
        : device(owner),
          svgf([[MPSSVGF alloc] initWithDevice:owner]),
          sum([[MPSImageAdd alloc] initWithDevice:owner]),
          quotient([[MPSImageDivide alloc] initWithDevice:owner]),
          product([[MPSImageMultiply alloc] initWithDevice:owner]) {}

    auto encode(const Illumination& request) -> std::expected<void, Failure>;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXTURE_VIEWS]

auto swizzle_texture(id<MTLTexture> source, MTLTextureSwizzleChannels order) -> id<MTLTexture> {
    return [source newTextureViewWithPixelFormat:source.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0U, 1U) slices:NSMakeRange(0U, 1U) swizzle:order];
}

// --- [TEMPORAL_HISTORY]

auto create_history(const Illumination& request, Light_layers<bool> albedos) -> Temporal_history {
    const auto queue = request.commands.commandQueue;
    const auto texture = [&](MTLPixelFormat format) {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:request.output.width height:request.output.height mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | (format == MTLPixelFormatR32Uint ? MTLTextureUsageRenderTarget : MTLTextureUsageUnknown);
        return [queue.device newTextureWithDescriptor:descriptor];
    };
    const auto layers = [&](MTLPixelFormat format) { return Light_textures{.diffuse = texture(format), .specular = albedos.specular ? texture(format) : nil}; };
    const auto frame = [&] { return Illumination_frame{.guide = texture(MTLPixelFormatRGBA16Float), .count = texture(MTLPixelFormatR32Uint), .moments = layers(MTLPixelFormatRG16Float)}; };
    return {
        .frames = {frame(), frame()},
        .accumulated = layers(MTLPixelFormatRGBA16Float),
        .scratch = {layers(MTLPixelFormatRGBA16Float), layers(MTLPixelFormatRGBA16Float)},
        .reflectance = {.diffuse = albedos.diffuse ? texture(MTLPixelFormatRGBA16Float) : nil, .specular = albedos.specular.value_or(false) ? texture(MTLPixelFormatRGBA16Float) : nil},
        .queue = queue,
        .albedos = albedos
    };
}

auto begin_accumulation(id<MTLCommandBuffer> commands, id<MTLTexture> count) -> std::expected<void, Failure> {
    MTLRenderPassDescriptor* const pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = count;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    return graphics::scheduling::required<id<MTLRenderCommandEncoder>>([commands renderCommandEncoderWithDescriptor:pass], nil, "clearing the illumination frame counts")
        .transform([](id<MTLRenderCommandEncoder> encoder) static { [encoder endEncoding]; });
}

// --- [REQUEST_DECODING]

auto resolve_request(const metal_illumination_request& request, id<MTLDevice> device) -> std::expected<Illumination, Failure> {
    const auto commands = (__bridge id<MTLCommandBuffer>)request.commands;
    const auto& diffuse = request.diffuse;
    const auto& specular = request.specular;
    const auto resolve = [&] {
        const auto layer = [](const metal_light_layer& source) static { return Light_layer{.light = (__bridge id<MTLTexture>)source.light, .albedo = (__bridge id<MTLTexture>)source.albedo}; };
        Illumination input{
            .commands = commands,
            .layers = {.diffuse = layer(diffuse), .specular = specular.light != nullptr ? std::optional{layer(specular)} : std::nullopt},
            .linear_depth = (__bridge id<MTLTexture>)request.linear_depth,
            .world_normal = (__bridge id<MTLTexture>)request.world_normal,
            .pixels_moved = (__bridge id<MTLTexture>)request.pixels_moved,
            .output = (__bridge id<MTLTexture>)request.output,
            .input_scale = request.input_scale,
            .depth_tolerance = request.depth_tolerance,
            .normal_exponent = request.normal_exponent,
            .luminance_tolerance = request.luminance_tolerance,
            .renewal = request.renewal,
            .rounds = request.rounds
        };
        const auto fits = [&](id<MTLTexture> _Nullable image) { return image == nil || (image.device == device && image.width == input.output.width && image.height == input.output.height); };
        const auto matches_output = [&] {
            return input.output.device == device && std::ranges::all_of(input.layers.all(), [&](const Light_layer& source) { return fits(source.light) && fits(source.albedo); })
                   && fits(input.linear_depth) && fits(input.world_normal) && fits(input.pixels_moved);
        };
        const auto has_valid_weights = [&] {
            const std::array values{input.input_scale, input.depth_tolerance, input.normal_exponent, input.luminance_tolerance};
            const auto positive = [](float weight) static { return std::isfinite(weight) && weight > 0.0F; };
            return std::ranges::all_of(values, positive) && std::isfinite(1.0F / input.depth_tolerance) && std::isfinite(1.0F / input.input_scale);
        };
        return !matches_output()                                   ? failure(Cause::invalid, "illumination textures must share one device and extent")
               : !has_valid_weights()                              ? failure(Cause::invalid, "input scale, tolerances and normal exponent must be finite and positive")
               : !(input.renewal >= 0.0F && input.renewal <= 1.0F) ? failure(Cause::invalid, "renewal lies outside 0 to 1")
               : input.rounds < metal_illumination_fewest_rounds || input.rounds > metal_illumination_most_rounds ? failure(Cause::invalid, "the filter takes 2 to 16 rounds")
                                                                                                                  : std::expected<Illumination, Failure>{std::move(input)};
    };
    return commands == nil                                    ? failure(Cause::invalid, "missing commands")
           : commands.device != device                        ? failure(Cause::invalid, "illumination command buffer and filter must share a device")
           : commands.status > MTLCommandBufferStatusEnqueued ? failure(Cause::invalid, "illumination requires a command buffer still open for encoding")
           : diffuse.light == nullptr || request.linear_depth == nullptr || request.world_normal == nullptr || request.output == nullptr
               ? failure(Cause::invalid, "missing light, depth, normal or output")
           : specular.light == nullptr && specular.albedo != nullptr ? failure(Cause::invalid, "specular albedo requires specular light")
                                                                     : resolve();
}

// --- [COMMAND_BUFFER_RESOURCES]

auto root_commands(id<MTLCommandBuffer> commands) -> id<MTLCommandBuffer> {
    return [commands isKindOfClass:MPSCommandBuffer.class] ? static_cast<MPSCommandBuffer*>(commands).rootCommandBuffer : commands;
}

}

// --- [IRRADIANCE_FILTERING]

auto metal_illumination_filter::encode(const Illumination& request) -> std::expected<void, Failure> {
    const auto commands = request.commands;
    const auto root = root_commands(commands);
    const auto output = request.output;
    const auto albedos = request.layers.transform([](const Light_layer& layer) static { return layer.albedo != nil; });
    auto prior = std::exchange(previous, std::nullopt);
    const bool reusable = prior && prior->albedos == albedos && prior->can_reproject(root, output);
    auto& history = reusable ? *prior : prior.emplace(create_history(request, albedos));
    const bool continuing = reusable && request.renewal < 1.0F && !std::islessgreater(history.irradiance_scale, request.input_scale);
    const auto& [current, last] = history.frames;
    const auto& [input, reprojected] = history.scratch;
    const auto& reflectance = history.reflectance;
    const auto& accumulated = history.accumulated;
    const auto& result = history.scratch[(request.rounds - 1U) % 2U];
    const auto& restored = history.scratch[request.rounds % 2U];
    const id<MTLTexture> depth = swizzle_texture(request.linear_depth, depth_red);
    const id<MTLTexture> normal = swizzle_texture(request.world_normal, normal_gba);
    const bool paired = request.layers.specular.has_value();
    const auto diffuse = albedos.diffuse ? restored.diffuse : result.diffuse;
    const auto specular = albedos.specular.value_or(false) ? restored.specular : result.specular;
    const auto total = paired ? (albedos.diffuse ? result.diffuse : restored.diffuse) : diffuse;
    const auto radiance = swizzle_texture(total, unweighted);
    const auto alpha = swizzle_texture(current.guide, opaque_black);
    const auto combine = [&](MPSImageArithmetic* kernel, id<MTLTexture> left, id<MTLTexture> right, id<MTLTexture> target, Arithmetic_parameters arithmetic) {
        kernel.primaryScale = arithmetic.left;
        kernel.secondaryScale = arithmetic.right;
        kernel.minimumValue = arithmetic.least;
        kernel.maximumValue = arithmetic.most;
        [kernel encodeToCommandBuffer:commands primaryTexture:left secondaryTexture:right destinationTexture:target];
    };
    const auto retain = [&] {
        NSMutableArray* const retained = [NSMutableArray new];
        const auto keep = [&](id _Nullable object) { std::ranges::for_each(filled(object), [&](id resource) { [retained addObject:resource]; }); };
        const auto hold = [&](const Light_textures& textures) {
            keep(textures.diffuse);
            keep(textures.specular);
        };
        std::ranges::for_each(std::initializer_list<id>{svgf, sum, quotient, product, request.linear_depth, request.world_normal, request.pixels_moved, normal, depth, radiance, alpha, output}, keep);
        std::ranges::for_each(request.layers.all(), [&](const Light_layer& layer) {
            keep(layer.light);
            keep(layer.albedo);
        });
        std::ranges::for_each(history.frames, [&](const Illumination_frame& frame) {
            keep(frame.guide);
            keep(frame.count);
            hold(frame.moments);
        });
        hold(reflectance);
        hold(accumulated);
        std::ranges::for_each(history.scratch, hold);
        return retained;
    };
    const auto filter = [&] {
        svgf.temporalWeighting = request.renewal > 0.0F ? MPSTemporalWeightingExponentialMovingAverage : MPSTemporalWeightingAverage;
        svgf.temporalReprojectionBlendFactor = request.renewal;
        svgf.depthWeight = request.depth_tolerance * history.depth_scale;
        svgf.normalWeight = request.normal_exponent;
        svgf.luminanceWeight = request.luminance_tolerance;
        combine(sum, normal, depth, current.guide, {.right = history.depth_scale, .most = max_half_value});
        const auto separate = [&](const Light_layer& layer, id<MTLTexture> albedo, id<MTLTexture> target) {
            std::ranges::for_each(filled(layer.albedo), [&](id<MTLTexture> color) { combine(sum, color, color, albedo, {.right = 0.0F, .least = min_reflectance}); });
            combine(albedo != nil ? quotient : sum,
                layer.light,
                albedo != nil ? albedo : layer.light,
                target,
                {.left = request.input_scale, .right = albedo != nil ? 1.0F : 0.0F, .least = 0.0F, .most = max_irradiance});
        };
        separate(request.layers.diffuse, reflectance.diffuse, input.diffuse);
        std::ranges::for_each(request.layers.specular, [&](const Light_layer& layer) { separate(layer, reflectance.specular, input.specular); });
        const auto motion = continuing ? request.pixels_moved : nil;
        [svgf encodeReprojectionToCommandBuffer:commands
                                  sourceTexture:input.diffuse
                                previousTexture:accumulated.diffuse
                             destinationTexture:reprojected.diffuse
                previousLuminanceMomentsTexture:last.moments.diffuse
             destinationLuminanceMomentsTexture:current.moments.diffuse
                                 sourceTexture2:input.specular
                               previousTexture2:accumulated.specular
                            destinationTexture2:reprojected.specular
               previousLuminanceMomentsTexture2:last.moments.specular
            destinationLuminanceMomentsTexture2:current.moments.specular
                      previousFrameCountTexture:last.count
                   destinationFrameCountTexture:current.count
                            motionVectorTexture:motion
                             depthNormalTexture:current.guide
                     previousDepthNormalTexture:(continuing ? last.guide : current.guide)];
        [svgf encodeVarianceEstimationToCommandBuffer:commands
                                        sourceTexture:reprojected.diffuse
                              luminanceMomentsTexture:current.moments.diffuse
                                   destinationTexture:input.diffuse
                                       sourceTexture2:reprojected.specular
                             luminanceMomentsTexture2:current.moments.specular
                                  destinationTexture2:input.specular
                                    frameCountTexture:current.count
                                   depthNormalTexture:current.guide];
        std::ranges::for_each(std::views::indices(request.rounds), [&](std::uint32_t round) {
            const auto& from = round == 0U ? input : round == 1U ? accumulated : history.scratch[(round - 1U) % 2U];
            const auto& into = round == 0U ? accumulated : history.scratch[round % 2U];
            [svgf encodeBilateralFilterToCommandBuffer:commands
                                          stepDistance:(1U << round)
                                         sourceTexture:from.diffuse
                                    destinationTexture:into.diffuse
                                        sourceTexture2:from.specular
                                   destinationTexture2:into.specular
                                    depthNormalTexture:current.guide];
        });
        std::ranges::for_each(filled(reflectance.diffuse), [&](id<MTLTexture> color) { combine(product, result.diffuse, color, restored.diffuse, {}); });
        std::ranges::for_each(filled(reflectance.specular), [&](id<MTLTexture> color) { combine(product, result.specular, color, restored.specular, {}); });
        std::ranges::for_each(filled(specular), [&](id<MTLTexture> light) { combine(sum, diffuse, light, total, {}); });
        combine(sum, radiance, alpha, output, {.left = 1.0F / request.input_scale});
        std::ranges::swap(history.frames[0], history.frames[1]);
    };
    const auto encode_frame = [&] {
        NSArray* const retained = root.retainedReferences ? nil : retain();
        const auto reset = [&] {
            history.pending.clear();
            history.irradiance_scale = request.input_scale;
            history.depth_scale = 1.0F / request.depth_tolerance;
            return begin_accumulation(commands, last.count);
        };
        Temporal_history::attach(root, retained);
        const auto ready = continuing ? std::expected<void, Failure>{} : reset();
        return ready.transform([&] {
            filter();
            const auto final = root_commands(commands);
            const auto continuation = final != root ? filled(final) : std::nullopt;
            history.pending.push_back(root);
            history.pending.append_range(continuation);
            std::ranges::for_each(continuation, [&](id<MTLCommandBuffer> next) { Temporal_history::attach(next, retained); });
            previous.emplace(std::move(history));
        });
    };
    const bool allocated = depth != nil && normal != nil && radiance != nil && alpha != nil && (!albedos.diffuse || reflectance.diffuse != nil)
                           && (!albedos.specular.value_or(false) || reflectance.specular != nil) && accumulated.present(paired) && input.present(paired) && reprojected.present(paired)
                           && std::ranges::all_of(history.frames, [&](const Illumination_frame& frame) { return frame.guide != nil && frame.count != nil && frame.moments.present(paired); });
    return allocated ? encode_frame() : failure(Cause::out_of_memory, "Metal could not allocate a texture for the light filter");
}

// --- [FILTER_INTERFACE]

extern "C" metal_status metal_illumination_filter_create(void* _Nullable device, metal_illumination_filter* _Nullable* _Nullable filter, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::report_handle(target_of(filter), target_of(error), [&] -> std::expected<metal_illumination_filter*, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        return gpu == nil                  ? failure(Cause::invalid, "missing Metal device")
               : MPSSupportsMTLDevice(gpu) ? std::expected<metal_illumination_filter*, Failure>{std::make_unique<metal_illumination_filter>(gpu).release()}
                                           : failure(Cause::unsupported, "This Metal device does not support the illumination filter");
    });
}

extern "C" void metal_illumination_filter_destroy(metal_illumination_filter* _Nullable filter) noexcept { const std::unique_ptr<metal_illumination_filter> owned{filter}; }

extern "C" metal_status metal_illumination_filter_encode(
    metal_illumination_filter* _Nullable filter, const metal_illumination_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::report_status(target_of(error), [&] -> std::expected<void, Failure> {
        const auto encode = [&](const Illumination& input) { return graphics::scheduling::exclusive(filter->encoding, [&] { return filter->encode(input); }); };
        return filter == nullptr || request == nullptr ? failure(Cause::invalid, "missing filter or request") : resolve_request(*request, filter->device).and_then(encode);
    });
}
