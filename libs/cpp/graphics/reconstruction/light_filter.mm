#import <Foundation/NSArray.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLRenderCommandEncoder.h>
#import <Metal/MTLRenderPass.h>
#import <Metal/MTLTexture.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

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
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "frames.h"
#include "graphics/scheduling/outcome.hpp"
#include "requests.hpp"

namespace {

using data::outcomes::each;
using graphics::reconstruction::accepted;
using graphics::reconstruction::check_texture;
using graphics::reconstruction::Extent;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::reported;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float max_half_value = 65'504.0F;
constexpr float max_irradiance = 255.0F;
constexpr float min_reflectance = 0x1p-10F;
constexpr float most_drift = 2.0F;

static_assert(max_irradiance * max_irradiance < max_half_value);

constexpr MTLTextureSwizzleChannels depth_red{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleZero, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels normal_gba{.red = MTLTextureSwizzleZero, .green = MTLTextureSwizzleRed, .blue = MTLTextureSwizzleGreen, .alpha = MTLTextureSwizzleBlue};
constexpr MTLTextureSwizzleChannels first_moment{.red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleZero, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleZero};
constexpr MTLTextureSwizzleChannels second_moment{.red = MTLTextureSwizzleZero, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleZero, .alpha = MTLTextureSwizzleZero};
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
    id<MTLTexture> motion;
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
};

}

struct reconstruction_light_filter {
    id<MTLDevice> _Nonnull device;
    MPSSVGF* _Nonnull svgf;
    MPSImageAdd* _Nonnull sum;
    MPSImageDivide* _Nonnull quotient;
    MPSImageMultiply* _Nonnull product;
    std::optional<Temporal_history> previous{};
    std::atomic_flag encoding{};

    explicit reconstruction_light_filter(id<MTLDevice> _Nonnull owner)
        : device(owner),
          svgf([[MPSSVGF alloc] initWithDevice:owner]),
          sum([[MPSImageAdd alloc] initWithDevice:owner]),
          quotient([[MPSImageDivide alloc] initWithDevice:owner]),
          product([[MPSImageMultiply alloc] initWithDevice:owner]) {}

    auto encode(const reconstruction_light& request, id<MTLCommandBuffer> commands) -> std::expected<NSArray*, Failure>;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXTURE_VIEWS]

auto swizzle_texture(id<MTLTexture> source, MTLTextureSwizzleChannels order) -> id<MTLTexture> {
    return [source newTextureViewWithPixelFormat:source.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0U, 1U) slices:NSMakeRange(0U, 1U) swizzle:order];
}

// --- [TEMPORAL_HISTORY]

auto layers_of(const reconstruction_light& request) -> Light_layers<reconstruction_light_layer> {
    return {.diffuse = request.diffuse, .specular = request.specular.light != nil ? std::optional{request.specular} : std::nullopt};
}

auto private_texture(id<MTLTexture> like, MTLPixelFormat format) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:like.width height:like.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | (format == MTLPixelFormatR32Uint ? MTLTextureUsageRenderTarget : MTLTextureUsageUnknown);
    return [like.device newTextureWithDescriptor:descriptor];
}

auto create_history(id<MTLTexture> output, id<MTLCommandQueue> queue, Light_layers<bool> albedos) -> Temporal_history {
    const auto texture = [&](MTLPixelFormat format) { return private_texture(output, format); };
    const auto layers = [&](MTLPixelFormat format) { return Light_textures{.diffuse = texture(format), .specular = albedos.specular ? texture(format) : nil}; };
    const auto frame = [&] { return Illumination_frame{.guide = texture(MTLPixelFormatRGBA16Float), .count = texture(MTLPixelFormatR32Uint), .moments = layers(MTLPixelFormatRG16Float)}; };
    return {
        .frames = {frame(), frame()},
        .accumulated = layers(MTLPixelFormatRGBA16Float),
        .scratch = {layers(MTLPixelFormatRGBA16Float), layers(MTLPixelFormatRGBA16Float)},
        .reflectance = {.diffuse = albedos.diffuse ? texture(MTLPixelFormatRGBA16Float) : nil, .specular = albedos.specular.value_or(false) ? texture(MTLPixelFormatRGBA16Float) : nil},
        .queue = queue,
        .motion = texture(MTLPixelFormatRG16Float),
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

auto check_request(const reconstruction_light& request, id<MTLCommandBuffer> _Nullable commands, id<MTLDevice> device) -> std::expected<void, Failure> {
    struct Plane {
        id<MTLTexture> _Nullable image;
        std::string_view field;
        bool needed;
    };

    const auto size = Extent::of(request.output);
    const std::array planes{
        Plane{.image = request.output, .field = "output", .needed = true},
        Plane{.image = request.diffuse.light, .field = "diffuse.light", .needed = true},
        Plane{.image = request.diffuse.albedo, .field = "diffuse.albedo", .needed = false},
        Plane{.image = request.specular.light, .field = "specular.light", .needed = request.specular.albedo != nil},
        Plane{.image = request.specular.albedo, .field = "specular.albedo", .needed = false},
        Plane{.image = request.depth, .field = "depth", .needed = true},
        Plane{.image = request.normal, .field = "normal", .needed = true},
        Plane{.image = request.motion, .field = "motion", .needed = false}
    };
    const auto positive = [](float weight) static { return std::isfinite(weight) && weight > 0.0F && std::isfinite(1.0F / weight); };
    return accepted({{.holds = commands != nil && commands.device == device && commands.status <= MTLCommandBufferStatusEnqueued,
                         .field = "commands",
                         .reason = "must be a Metal 3 command buffer of the filter's device, still open for encoding"},
                        {.holds = positive(request.input_scale), .field = "input_scale", .reason = "must be finite and positive"},
                        {.holds = positive(request.depth_tolerance), .field = "depth_tolerance", .reason = "must be finite and positive"},
                        {.holds = positive(request.normal_exponent), .field = "normal_exponent", .reason = "must be finite and positive"},
                        {.holds = positive(request.luminance_tolerance), .field = "luminance_tolerance", .reason = "must be finite and positive"},
                        {.holds = request.renewal >= 0.0F && request.renewal <= 1.0F, .field = "renewal", .reason = "lies outside 0 to 1"},
                        {.holds = request.rounds >= 2U && request.rounds <= 16U, .field = "rounds", .reason = "lies outside 2 to 16"}})
        .and_then([&] { return each(planes, [&](const Plane& plane) { return check_texture(plane.image, device, size, plane.field, plane.needed); }); });
}

// --- [COMMAND_BUFFER_RESOURCES]

auto root_commands(id<MTLCommandBuffer> commands) -> id<MTLCommandBuffer> {
    return [commands isKindOfClass:MPSCommandBuffer.class] ? static_cast<MPSCommandBuffer*>(commands).rootCommandBuffer : commands;
}

}

// --- [IRRADIANCE_FILTERING]

auto reconstruction_light_filter::encode(const reconstruction_light& request, id<MTLCommandBuffer> commands) -> std::expected<NSArray*, Failure> {
    const auto root = root_commands(commands);
    const id<MTLTexture> output = request.output;
    const auto light = layers_of(request);
    const auto albedos = light.transform([](const reconstruction_light_layer& layer) static { return layer.albedo != nil; });
    auto prior = std::exchange(previous, std::nullopt);
    const bool reusable = prior && prior->albedos == albedos && prior->can_reproject(root, output);
    auto& history = reusable ? *prior : prior.emplace(create_history(output, commands.commandQueue, albedos));
    const bool continuing = reusable && request.reset == 0U && request.renewal < 1.0F;
    const auto growth = continuing ? request.input_scale / history.irradiance_scale : 1.0F;
    const auto drift = growth > most_drift || growth < 1.0F / most_drift ? std::optional{growth} : std::nullopt;
    const auto& [current, last] = history.frames;
    const auto& [input, reprojected] = history.scratch;
    const auto& reflectance = history.reflectance;
    const auto& accumulated = history.accumulated;
    const auto& result = history.scratch[(request.rounds - 1U) % 2U];
    const auto& restored = history.scratch[request.rounds % 2U];
    const id<MTLTexture> depth = swizzle_texture(request.depth, depth_red);
    const id<MTLTexture> normal = swizzle_texture(request.normal, normal_gba);
    const bool paired = light.specular.has_value();
    const auto diffuse = albedos.diffuse ? restored.diffuse : result.diffuse;
    const auto specular = albedos.specular.value_or(false) ? restored.specular : result.specular;
    const auto total = paired ? (albedos.diffuse ? result.diffuse : restored.diffuse) : diffuse;
    const auto radiance = swizzle_texture(total, unweighted);
    const auto alpha = swizzle_texture(current.guide, opaque_black);
    const auto renewed = [&](const Light_textures& held) {
        const auto like = [&](id<MTLTexture> _Nullable image) { return image != nil ? private_texture(image, image.pixelFormat) : nil; };
        return drift ? Light_textures{.diffuse = like(held.diffuse), .specular = like(held.specular)} : held;
    };
    const auto rescaled = renewed(accumulated);
    const auto moments = renewed(last.moments);
    NSMutableArray* const resources = [NSMutableArray new];
    const auto keep = [&](id _Nullable object) { std::ranges::for_each(filled(object), [&](id resource) { [resources addObject:resource]; }); };
    const auto combine = [&](MPSImageArithmetic* kernel, id<MTLTexture> left, id<MTLTexture> right, id<MTLTexture> target, Arithmetic_parameters arithmetic) {
        kernel.primaryScale = arithmetic.left;
        kernel.secondaryScale = arithmetic.right;
        kernel.minimumValue = arithmetic.least;
        kernel.maximumValue = arithmetic.most;
        [kernel encodeToCommandBuffer:commands primaryTexture:left secondaryTexture:right destinationTexture:target];
    };
    const auto retain = [&] {
        const auto hold = [&](const Light_textures& textures) {
            keep(textures.diffuse);
            keep(textures.specular);
        };
        std::ranges::for_each(std::initializer_list<id>{svgf, sum, quotient, product, request.depth, request.normal, request.motion, history.motion, normal, depth, radiance, alpha, output}, keep);
        std::ranges::for_each(light.all(), [&](const reconstruction_light_layer& layer) {
            keep(layer.light);
            keep(layer.albedo);
        });
        std::ranges::for_each(history.frames, [&](const Illumination_frame& frame) {
            keep(frame.guide);
            keep(frame.count);
            hold(frame.moments);
        });
        std::ranges::for_each(std::array{reflectance, accumulated, rescaled, moments, input, reprojected}, hold);
    };
    const auto rescale = [&](float ratio) {
        const auto brighten = [&](id<MTLTexture> _Nullable from, id<MTLTexture> into) {
            std::ranges::for_each(filled(from), [&](id<MTLTexture> image) { combine(sum, image, image, into, {.left = ratio, .right = 0.0F, .most = max_irradiance}); });
        };
        const auto spread = [&](id<MTLTexture> _Nullable from, id<MTLTexture> into) {
            std::ranges::for_each(filled(from), [&](id<MTLTexture> image) {
                const auto first = swizzle_texture(image, first_moment);
                const auto second = swizzle_texture(image, second_moment);
                const auto bounded = history.scratch[0].diffuse;
                combine(sum, first, first, bounded, {.left = ratio, .right = 0.0F, .most = max_irradiance});
                combine(sum, bounded, second, into, {.right = ratio * ratio, .most = max_irradiance * max_irradiance});
                keep(first);
                keep(second);
            });
        };
        brighten(accumulated.diffuse, rescaled.diffuse);
        brighten(accumulated.specular, rescaled.specular);
        spread(last.moments.diffuse, moments.diffuse);
        spread(last.moments.specular, moments.specular);
        history.accumulated = rescaled;
        history.frames[1].moments = moments;
        history.irradiance_scale = request.input_scale;
    };
    const auto filter = [&] {
        const auto scale = history.irradiance_scale;
        svgf.temporalWeighting = request.renewal > 0.0F ? MPSTemporalWeightingExponentialMovingAverage : MPSTemporalWeightingAverage;
        svgf.temporalReprojectionBlendFactor = request.renewal;
        svgf.depthWeight = request.depth_tolerance * history.depth_scale;
        svgf.normalWeight = request.normal_exponent;
        svgf.luminanceWeight = request.luminance_tolerance;
        combine(sum, normal, depth, current.guide, {.right = history.depth_scale, .most = max_half_value});
        const auto separate = [&](const reconstruction_light_layer& layer, id<MTLTexture> albedo, id<MTLTexture> target) {
            std::ranges::for_each(filled(static_cast<id<MTLTexture>>(layer.albedo)), [&](id<MTLTexture> color) { combine(sum, color, color, albedo, {.right = 0.0F, .least = min_reflectance}); });
            combine(albedo != nil ? quotient : sum,
                layer.light,
                albedo != nil ? albedo : layer.light,
                target,
                {.left = scale, .right = albedo != nil ? 1.0F : 0.0F, .least = 0.0F, .most = max_irradiance});
        };
        separate(light.diffuse, reflectance.diffuse, input.diffuse);
        std::ranges::for_each(light.specular, [&](const reconstruction_light_layer& layer) { separate(layer, reflectance.specular, input.specular); });
        const id<MTLTexture> back = continuing ? request.motion : nil;
        std::ranges::for_each(filled(back), [&](id<MTLTexture> motion) { combine(sum, motion, motion, history.motion, {.left = -1.0F, .right = 0.0F}); });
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
                            motionVectorTexture:(back != nil ? history.motion : nil)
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
        std::ranges::for_each(filled(specular), [&](id<MTLTexture> added) { combine(sum, diffuse, added, total, {}); });
        combine(sum, radiance, alpha, output, {.left = 1.0F / scale});
        std::ranges::swap(history.frames[0], history.frames[1]);
    };
    const auto encode_frame = [&] {
        const auto restart = [&] {
            history.pending.clear();
            history.irradiance_scale = request.input_scale;
            history.depth_scale = 1.0F / request.depth_tolerance;
            return begin_accumulation(commands, last.count);
        };
        retain();
        std::ranges::for_each(drift, rescale);
        const auto ready = continuing ? std::expected<void, Failure>{} : restart();
        return ready.transform([&] -> NSArray* {
            filter();
            const auto final = root_commands(commands);
            history.pending.push_back(root);
            history.pending.append_range(final != root ? filled(final) : std::nullopt);
            previous.emplace(std::move(history));
            return resources;
        });
    };
    const bool allocated = depth != nil && normal != nil && radiance != nil && alpha != nil && history.motion != nil && (!albedos.diffuse || reflectance.diffuse != nil)
                           && (!albedos.specular.value_or(false) || reflectance.specular != nil)
                           && std::ranges::all_of(std::array{accumulated, input, reprojected, rescaled, moments}, [&](const Light_textures& held) { return held.present(paired); })
                           && std::ranges::all_of(history.frames, [&](const Illumination_frame& frame) { return frame.guide != nil && frame.count != nil && frame.moments.present(paired); });
    return allocated ? encode_frame() : failure(Cause::out_of_memory, "Metal could not allocate a texture for the light filter");
}

// --- [LIGHT_FILTER_API]

auto reconstruction_light_filter_create(METAL_OBJECT(MTLDevice) device, reconstruction_light_filter* _Nullable* _Nonnull filter, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        *filter = nullptr;
        const auto supported = [](id<MTLDevice> gpu) static {
            return MPSSupportsMTLDevice(gpu) ? std::expected<id<MTLDevice>, Failure>{gpu} : failure(Cause::unsupported, "this Metal device does not support the light filter");
        };
        return graphics::scheduling::required(static_cast<id<MTLDevice>>(device), nil, "a light filter needs a Metal device", Cause::missing).and_then(supported).transform([&](id<MTLDevice> gpu) {
            *filter = std::make_unique<reconstruction_light_filter>(gpu).release();
        });
    });
}

auto reconstruction_light_filter_encode(
    reconstruction_light_filter* filter, const reconstruction_light* light, METAL_OBJECT(MTLCommandBuffer) commands, void* _Nullable* _Nullable resources, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return check_request(*light, commands, filter->device)
            .and_then([&] { return graphics::scheduling::exclusive(filter->encoding, [&] { return filter->encode(*light, commands); }); })
            .transform([&](NSArray* held) { graphics::reconstruction::hand_over(held, commands, resources); });
    });
}

auto reconstruction_light_filter_destroy(reconstruction_light_filter* _Nullable filter) noexcept -> void { const std::unique_ptr<reconstruction_light_filter> ended{filter}; }
