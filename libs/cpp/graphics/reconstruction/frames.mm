#include "frames.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <numbers>
#include <optional>
#include <ranges>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/reconstruction/interface_digest.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::valid;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Effect : std::uint8_t { enlarged, gathered, denoised, between };

enum class Place : std::uint8_t { rendered, moving, shown };

constexpr auto most_inputs = 11UZ;

struct Extent {
    NSUInteger width;
    NSUInteger height;

    static auto of(id<MTLTexture> image) -> Extent { return {.width = image.width, .height = image.height}; }

    static auto of(metal_grid_origin size) -> Extent { return {.width = size.x, .height = size.y}; }

    auto within(Extent bounds, metal_grid_origin origin = {}) const -> bool {
        return width <= bounds.width && height <= bounds.height && origin.x <= bounds.width - width && origin.y <= bounds.height - height;
    }

    auto operator==(const Extent&) const noexcept -> bool = default;
};

struct Key {
    Effect effect;
    reconstruction_commands commands;
    Extent rendered;
    Extent shown;
    std::array<MTLPixelFormat, most_inputs> formats{};
    MTLPixelFormat output;
    reconstruction_color_mode mode{};
    bool measures_exposure{};
    bool jittered_motion{};
    bool enlarged_motion{};
    bool resizes{};
    bool keeps_previous{};

    auto operator==(const Key&) const noexcept -> bool = default;
};

struct Made {
    Key key;
    id effect;
    bool started{};
};

struct Slot {
    std::optional<Made> current{};
    std::optional<Made> prepared{};

    auto find(const Key& key) const -> std::optional<Made> {
        const auto matching = [&](const Made& made) { return made.key == key ? std::optional{made} : std::nullopt; };
        return current.and_then(matching).or_else([&] { return prepared.and_then(matching); });
    }
};

struct Building {
    id<MTLDevice> device;
    id<MTL4Compiler> _Nullable compiler;
    id<MTLFXFrameInterpolatableScaler> _Nullable enlarging{};
    bool waits{};
};

template <typename Descriptor, typename Scaler>
struct Input {
    Place place;
    id<MTLTexture> _Nullable (*read)(const reconstruction_frame&);
    void (*describe)(Descriptor*, MTLPixelFormat);
    MTLTextureUsage (*usage)(Scaler);
    void (*bind)(Scaler, id<MTLTexture> _Nullable);
};

template <typename Descriptor, typename Scaler, std::size_t Count>
struct Form {
    std::array<Input<Descriptor, Scaler>, Count> inputs;
    void (*describe)(Descriptor*, const Key&, const Building&);
    id _Nullable (*make)(Descriptor*, const Building&);
    void (*configure)(Scaler, const reconstruction_frame&, const Key&, bool);
    void (*encode)(Scaler, id<NSObject>);
};

// --- [EFFECTS]

#define INPUT(where, member, texture, ...) \
    {.place = Place::where, .read = [](const reconstruction_frame& frame) static->id<MTLTexture> _Nullable {return texture; \
    } \
    , \
        .describe = \
            [](auto descriptor, MTLPixelFormat format) static { \
                descriptor.member##TextureFormat = format; \
                __VA_ARGS__ \
            }, \
        .usage = [](auto scaler) static { return scaler.member##TextureUsage; }, .bind = [](auto scaler, id<MTLTexture> _Nullable image) static { scaler.member##Texture = image; } \
    }

#define OPTIONAL_INPUT(where, member, texture) INPUT(where, member, texture, descriptor.member##TextureEnabled = format != MTLPixelFormatInvalid;)

constexpr auto encode_scaler = [](auto scaler, auto commands) static { [scaler encodeToCommandBuffer:commands]; };

constexpr auto place_frame = [](auto scaler, const reconstruction_frame& frame) static {
    scaler.jitterOffsetX = -frame.jitter.x;
    scaler.jitterOffsetY = -frame.jitter.y;
    scaler.motionVectorScaleX = frame.motion_scale.x;
    scaler.motionVectorScaleY = frame.motion_scale.y;
    scaler.depthReversed = frame.depth_reversed != 0U;
};

auto matrix(const metal_packed_float4x4& packed) -> simd_float4x4 {
    const auto row = [&](std::size_t index) {
        const auto& held = std::span{packed.rows}[index];
        return simd_float4{held.x, held.y, held.z, held.w};
    };
    return simd_matrix_from_rows(row(0U), row(1U), row(2U), row(3U));
}

auto filled_extent(const reconstruction_frame& frame, Extent whole) -> Extent { return frame.content_size.x != 0U ? Extent::of(frame.content_size) : whole; }

constexpr Form<MTLFXSpatialScalerDescriptor, id<MTLFXSpatialScalerBase>, 1UZ> enlarged_form{
    .inputs = {{INPUT(rendered, color, frame.color)}},
    .describe =
        [](MTLFXSpatialScalerDescriptor* descriptor, const Key& key, const Building&) static {
            constexpr std::array modes{MTLFXSpatialScalerColorProcessingModePerceptual, MTLFXSpatialScalerColorProcessingModeLinear, MTLFXSpatialScalerColorProcessingModeHDR};
            descriptor.colorProcessingMode = modes[key.mode];
        },
    .make = [](MTLFXSpatialScalerDescriptor* descriptor, const Building& with) static->id _Nullable {
        return with.compiler != nil ? static_cast<id>([descriptor newSpatialScalerWithDevice:with.device compiler:with.compiler])
                                    : static_cast<id>([descriptor newSpatialScalerWithDevice:with.device]);

}

,
    .configure =
        [](id<MTLFXSpatialScalerBase> scaler, const reconstruction_frame& frame, const Key& key, bool) static {
            const auto content = filled_extent(frame, key.rendered);
            scaler.inputContentWidth = content.width;
            scaler.inputContentHeight = content.height;
        },
    .encode = [](id<MTLFXSpatialScalerBase> scaler, id<NSObject> commands) static {
        [scaler conformsToProtocol:@protocol(MTL4FXSpatialScaler)] ? encode_scaler(static_cast<id<MTL4FXSpatialScaler>>(scaler), static_cast<id<MTL4CommandBuffer>>(commands))
                                                                   : encode_scaler(static_cast<id<MTLFXSpatialScaler>>(scaler), static_cast<id<MTLCommandBuffer>>(commands));
    }
}
;

constexpr Form<MTLFXTemporalScalerDescriptor, id<MTLFXTemporalScalerBase>, 4UZ> gathered_form{
    .inputs = {{INPUT(rendered, color, frame.color), INPUT(rendered, depth, frame.depth), INPUT(moving, motion, frame.motion), OPTIONAL_INPUT(rendered, reactiveMask, frame.reactive)}},
    .describe =
        [](MTLFXTemporalScalerDescriptor* descriptor, const Key& key, const Building& with) static {
            descriptor.autoExposureEnabled = key.measures_exposure;
            descriptor.requiresSynchronousInitialization = with.waits;
            descriptor.jitteredMotionVectorsEnabled = key.jittered_motion;
            descriptor.outputResolutionMotionVectorsEnabled = key.enlarged_motion;
            descriptor.inputContentPropertiesEnabled = key.resizes;
            descriptor.inputContentMinScale = key.resizes ? [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:with.device] : descriptor.inputContentMinScale;
            descriptor.inputContentMaxScale = key.resizes ? [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:with.device] : descriptor.inputContentMaxScale;
        },
    .make = [](MTLFXTemporalScalerDescriptor* descriptor, const Building& with) static->id _Nullable {
        return with.compiler != nil ? static_cast<id>([descriptor newTemporalScalerWithDevice:with.device compiler:with.compiler])
                                    : static_cast<id>([descriptor newTemporalScalerWithDevice:with.device]);
}
,
    .configure =
        [](id<MTLFXTemporalScalerBase> scaler, const reconstruction_frame& frame, const Key& key, bool restarts) static {
            const auto content = filled_extent(frame, key.rendered);
            const auto [x, y] = frame.content_origin;
            place_frame(scaler, frame);
            scaler.reset = restarts;
            scaler.inputContentWidth = content.width;
            scaler.inputContentHeight = content.height;
            scaler.colorContentOffsetX = scaler.depthContentOffsetX = x;
            scaler.colorContentOffsetY = scaler.depthContentOffsetY = y;
            scaler.motionContentOffsetX = key.enlarged_motion ? 0U : x;
            scaler.motionContentOffsetY = key.enlarged_motion ? 0U : y;
            scaler.reactiveMaskContentOffsetX = frame.reactive != nil ? x : 0U;
            scaler.reactiveMaskContentOffsetY = frame.reactive != nil ? y : 0U;
            scaler.exposureTexture = frame.exposure;
            scaler.preExposure = frame.pre_exposure;
        },
    .encode = [](id<MTLFXTemporalScalerBase> scaler, id<NSObject> commands) static {
        [scaler conformsToProtocol:@protocol(MTL4FXTemporalScaler)] ? encode_scaler(static_cast<id<MTL4FXTemporalScaler>>(scaler), static_cast<id<MTL4CommandBuffer>>(commands))
                                                                    : encode_scaler(static_cast<id<MTLFXTemporalScaler>>(scaler), static_cast<id<MTLCommandBuffer>>(commands));
    }
}
;

constexpr Form<MTLFXTemporalDenoisedScalerDescriptor, id<MTLFXTemporalDenoisedScalerBase>, most_inputs> denoised_form{
    .inputs =
        {{INPUT(rendered, color, frame.color),
            INPUT(rendered, depth, frame.depth),
            INPUT(rendered, motion, frame.motion),
            INPUT(rendered, diffuseAlbedo, frame.guides->diffuse_albedo),
            INPUT(rendered, specularAlbedo, frame.guides->specular_albedo),
            INPUT(rendered, normal, frame.guides->normal),
            INPUT(rendered, roughness, frame.guides->roughness),
            OPTIONAL_INPUT(rendered, specularHitDistance, frame.guides->hit_distance),
            OPTIONAL_INPUT(rendered, denoiseStrengthMask, frame.guides->strength),
            OPTIONAL_INPUT(rendered, transparencyOverlay, frame.guides->overlay),
            OPTIONAL_INPUT(rendered, reactiveMask, frame.reactive)}},
    .describe =
        [](MTLFXTemporalDenoisedScalerDescriptor* descriptor, const Key& key, const Building& with) static {
            descriptor.autoExposureEnabled = key.measures_exposure;
            descriptor.requiresSynchronousInitialization = with.waits;
        },
    .make = [](MTLFXTemporalDenoisedScalerDescriptor* descriptor, const Building& with) static->id _Nullable {
        return with.compiler != nil ? static_cast<id>([descriptor newTemporalDenoisedScalerWithDevice:with.device compiler:with.compiler])
                                    : static_cast<id>([descriptor newTemporalDenoisedScalerWithDevice:with.device]);
}
,
    .configure =
        [](id<MTLFXTemporalDenoisedScalerBase> scaler, const reconstruction_frame& frame, const Key&, bool restarts) static {
            place_frame(scaler, frame);
            scaler.shouldResetHistory = restarts;
            scaler.worldToViewMatrix = matrix(frame.world_to_view);
            scaler.viewToClipMatrix = matrix(frame.view_to_clip);
            scaler.exposureTexture = frame.exposure;
            scaler.preExposure = frame.pre_exposure;
        },
    .encode = [](id<MTLFXTemporalDenoisedScalerBase> scaler, id<NSObject> commands) static {
        [scaler conformsToProtocol:@protocol(MTL4FXTemporalDenoisedScaler)] ? encode_scaler(static_cast<id<MTL4FXTemporalDenoisedScaler>>(scaler), static_cast<id<MTL4CommandBuffer>>(commands))
                                                                            : encode_scaler(static_cast<id<MTLFXTemporalDenoisedScaler>>(scaler), static_cast<id<MTLCommandBuffer>>(commands));
    }
}
;

struct Lens {
    float nearest;
    float farthest;
    float field_of_view;
    float aspect;

    static auto of(const reconstruction_frame& frame) -> Lens {
        const auto clip = matrix(frame.view_to_clip);
        const auto spreads = clip.columns[2].w;
        const auto distance = [&](float depth) {
            const auto along = spreads != 0.0F ? clip.columns[3].z / (depth - clip.columns[2].z * spreads) : (clip.columns[3].z - depth) / clip.columns[2].z;
            return std::isfinite(along) ? std::abs(along) : FLT_MAX;
        };
        const auto front = frame.depth_reversed != 0U ? 1.0F : 0.0F;
        constexpr auto degrees = 180.0F / std::numbers::pi_v<float>;
        return {
            .nearest = distance(front),
            .farthest = distance(1.0F - front),
            .field_of_view = spreads != 0.0F ? 2.0F * degrees * std::atan(1.0F / std::abs(clip.columns[1].y)) : 0.0F,
            .aspect = std::abs(clip.columns[1].y / clip.columns[0].x)
        };
    }
};

constexpr Form<MTLFXFrameInterpolatorDescriptor, id<MTLFXFrameInterpolatorBase>, 6UZ> between_form{
    .inputs = {
        {INPUT(shown, color, frame.color),
            INPUT(rendered, depth, frame.depth),
            INPUT(rendered, motion, frame.motion),
            INPUT(shown, ui, frame.interval->overlay),
            {.place = Place::shown, .read = [](const reconstruction_frame& frame) static->id<MTLTexture> _Nullable {return frame.interval->previous;
}
, .describe = [](MTLFXFrameInterpolatorDescriptor* descriptor, MTLPixelFormat format) static { descriptor.requiresPrevColorTexture = format != MTLPixelFormatInvalid; },
    .usage = [](id<MTLFXFrameInterpolatorBase> scaler) static { return scaler.colorTextureUsage; },
    .bind = [](id<MTLFXFrameInterpolatorBase> scaler, id<MTLTexture> _Nullable image) static { scaler.prevColorTexture = image; }
}
, {
    .place = Place::shown, .read = [](const reconstruction_frame& frame) static->id<MTLTexture> _Nullable { return frame.interval->distortion; }
    , .describe = [](MTLFXFrameInterpolatorDescriptor* descriptor, MTLPixelFormat format) static { descriptor.distortionTextureEnabled = format != MTLPixelFormatInvalid; },
        .usage = [](id<MTLFXFrameInterpolatorBase>) static -> MTLTextureUsage { return MTLTextureUsageShaderRead; },
        .bind = [](id<MTLFXFrameInterpolatorBase> scaler, id<MTLTexture> _Nullable image) static { scaler.distortionTexture = image; }
}
}
}
, .describe = [](MTLFXFrameInterpolatorDescriptor* descriptor, const Key&, const Building& with) static { descriptor.scaler = with.enlarging; },
    .make = [](MTLFXFrameInterpolatorDescriptor* descriptor, const Building& with) static->id _Nullable {
    return with.compiler != nil ? static_cast<id>([descriptor newFrameInterpolatorWithDevice:with.device compiler:with.compiler])
                                : static_cast<id>([descriptor newFrameInterpolatorWithDevice:with.device]);
}
,
    .configure =
        [](id<MTLFXFrameInterpolatorBase> scaler, const reconstruction_frame& frame, const Key& key, bool restarts) static {
            const auto content = filled_extent(frame, key.rendered);
            const auto lens = Lens::of(frame);
            place_frame(scaler, frame);
            scaler.shouldResetHistory = restarts;
            scaler.contentWidth = content.width;
            scaler.contentHeight = content.height;
            scaler.depthContentOffsetX = scaler.motionContentOffsetX = frame.content_origin.x;
            scaler.depthContentOffsetY = scaler.motionContentOffsetY = frame.content_origin.y;
            scaler.distortionWidth = key.shown.width;
            scaler.distortionHeight = key.shown.height;
            scaler.deltaTime = frame.interval->seconds;
            scaler.nearPlane = lens.nearest;
            scaler.farPlane = lens.farthest;
            scaler.fieldOfView = lens.field_of_view;
            scaler.aspectRatio = lens.aspect;
            scaler.worldToViewMatrix = matrix(frame.world_to_view);
            scaler.viewToClipMatrix = matrix(frame.view_to_clip);
            scaler.uiTextureComposited = frame.interval->overlay_composited != 0U;
        },
    .encode = [](id<MTLFXFrameInterpolatorBase> scaler, id<NSObject> commands) static {
        [scaler conformsToProtocol:@protocol(MTL4FXFrameInterpolator)] ? encode_scaler(static_cast<id<MTL4FXFrameInterpolator>>(scaler), static_cast<id<MTL4CommandBuffer>>(commands))
                                                                       : encode_scaler(static_cast<id<MTLFXFrameInterpolator>>(scaler), static_cast<id<MTLCommandBuffer>>(commands));
    }
}
;

#undef OPTIONAL_INPUT
#undef INPUT

// --- [OPERATIONS] ----------------------------------------------------------------------

auto with_form(Effect effect, auto visit) {
    switch (effect) {
    case Effect::enlarged:
        return visit(enlarged_form);
    case Effect::gathered:
        return visit(gathered_form);
    case Effect::denoised:
        return visit(denoised_form);
    case Effect::between:
        return visit(between_form);
    }
    __builtin_verbose_trap("reconstruction", "a frame names no MetalFX effect");
}

auto effect_of(const reconstruction_frame& frame) -> Effect {
    return frame.interval != nullptr ? Effect::between : frame.guides != nullptr ? Effect::denoised : frame.motion != nil ? Effect::gathered : Effect::enlarged;
}

// --- [SUPPORT]

struct Reach {
    float least{1.0F};
    float most{std::numeric_limits<float>::infinity()};

    auto holds(Extent from, Extent into) const -> bool {
        const auto grows = [&](NSUInteger shorter, NSUInteger longer) {
            const auto growth = static_cast<float>(longer) / static_cast<float>(shorter);
            return growth >= least && growth <= most;
        };
        return grows(from.width, into.width) && grows(from.height, into.height);
    }
};

auto reach_of(Effect effect, id<MTLDevice> device) -> Reach {
    switch (effect) {
    case Effect::gathered:
        return {.least = [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:device], .most = [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:device]};
    case Effect::denoised:
        return {
            .least = [MTLFXTemporalDenoisedScalerDescriptor supportedInputContentMinScaleForDevice:device],
            .most = [MTLFXTemporalDenoisedScalerDescriptor supportedInputContentMaxScaleForDevice:device]
        };
    case Effect::enlarged:
    case Effect::between:
        return {};
    }
    return {};
}

template <typename Descriptor>
auto runs(id<MTLDevice> device, reconstruction_commands commands) -> bool {
    return commands == reconstruction_commands_metal4 ? [Descriptor supportsMetal4FX:device] : [Descriptor supportsDevice:device];
}

auto runs(Effect effect, id<MTLDevice> device, reconstruction_commands commands) -> bool {
    return with_form(effect, [&]<typename Descriptor, typename Scaler, std::size_t Count>(const Form<Descriptor, Scaler, Count>&) { return runs<Descriptor>(device, commands); });
}

auto support_of(Effect effect, id<MTLDevice> device) -> reconstruction_effect_support {
    const auto reach = reach_of(effect, device);
    return {
        .metal3 = runs(effect, device, reconstruction_commands_metal3), .metal4 = runs(effect, device, reconstruction_commands_metal4), .least_enlargement = reach.least, .most_enlargement = reach.most
    };
}

// --- [FRAME_DECODING]

auto key_of(const reconstruction_frame& frame, reconstruction_commands commands, id<MTLDevice> device) -> std::expected<Key, Failure> {
    const auto effect = effect_of(frame);
    const bool moving = effect != Effect::enlarged;
    const auto present = [&] {
        const auto guides = borrowed(frame.guides);
        const bool guided = effect != Effect::denoised || (guides->diffuse_albedo != nil && guides->specular_albedo != nil && guides->normal != nil && guides->roughness != nil);
        return frame.color == nil || frame.output == nil               ? failure(Cause::missing, "a frame needs its picture and an output")
               : moving && (frame.depth == nil || frame.motion == nil) ? failure(Cause::missing, "a frame that keeps history needs depth and motion")
               : !guided                                               ? failure(Cause::missing, "the noise guides need both albedos, normals and roughness")
               : !runs(effect, device, commands)                       ? failure(Cause::unsupported, "MetalFX lacks this effect for the device and its commands")
                                                                       : std::expected<void, Failure>{};
    };
    const auto described = [&] {
        const auto shown = Extent::of(frame.output);
        const auto rendered = Extent::of(effect == Effect::between ? frame.depth : frame.color);
        const auto motion = moving ? Extent::of(frame.motion) : rendered;
        Key key{
            .effect = effect,
            .commands = commands,
            .rendered = rendered,
            .shown = shown,
            .output = frame.output.pixelFormat,
            .mode = effect == Effect::enlarged ? frame.color_mode : reconstruction_color_mode_perceptual,
            .measures_exposure = frame.exposure == nil && (effect == Effect::gathered || effect == Effect::denoised),
            .jittered_motion = frame.motion_jittered != 0U,
            .enlarged_motion = effect == Effect::gathered && motion != rendered && motion == shown,
            .resizes = effect == Effect::gathered && frame.content_size.x != 0U,
            .keeps_previous = effect == Effect::between && frame.interval->previous == nil
        };
        const auto content = filled_extent(frame, rendered);
        const std::array sizes{rendered, key.enlarged_motion ? shown : rendered, shown};
        const auto reach = effect == Effect::between ? Reach{} : reach_of(effect, device);
        with_form(effect, [&](const auto& form) {
            std::ranges::transform(form.inputs, key.formats.begin(), [&](const auto& input) {
                const id<MTLTexture> image = input.read(frame);
                return image != nil ? image.pixelFormat : MTLPixelFormatInvalid;
            });
        });
        const bool fits = with_form(effect, [&](const auto& form) {
            return std::ranges::all_of(form.inputs, [&](const auto& input) {
                const id<MTLTexture> image = input.read(frame);
                return image == nil || (image.device == device && image.textureType == MTLTextureType2D && Extent::of(image) == sizes[std::to_underlying(input.place)]);
            });
        });
        const std::array placed{frame.jitter.x, frame.jitter.y, frame.motion_scale.x, frame.motion_scale.y};
        const auto exposure = frame.exposure;
        return valid(
            {{.holds = fits, .reason = "every texture of a frame is two-dimensional, on the scaler's device and at the size of its part"},
                {.holds = frame.output.device == device && frame.output.textureType == MTLTextureType2D && !frame.output.framebufferOnly && frame.output.storageMode != MTLStorageModeMemoryless,
                    .reason = "the output must be a two-dimensional texture on the scaler's device that other passes can write"},
                {.holds = (frame.content_size.x == 0U) == (frame.content_size.y == 0U) && content.within(rendered, frame.content_origin), .reason = "the filled region reaches past its textures"},
                {.holds = effect != Effect::denoised || content == rendered, .reason = "MetalFX denoises whole textures alone"},
                {.holds = frame.color_mode <= reconstruction_color_mode_hdr, .reason = "the color mode names no encoding"},
                {.holds = effect != Effect::enlarged || (frame.content_origin.x == 0U && frame.content_origin.y == 0U), .reason = "a picture without motion is filled from its first pixel"},
                {.holds = reach.holds(content, shown), .reason = "MetalFX cannot enlarge by this much on the device"},
                {.holds = !key.jittered_motion || effect == Effect::gathered, .reason = "MetalFX removes jitter from motion for temporal enlargement alone"},
                {.holds = !moving || std::ranges::all_of(placed, [](float value) static { return std::isfinite(value); }), .reason = "jitter and the scale of motion must be finite"},
                {.holds = !moving || effect == Effect::between || (frame.pre_exposure > 0.0F && std::isfinite(frame.pre_exposure)), .reason = "the exposure already in the picture must be positive"},
                {.holds = exposure == nil || (exposure.pixelFormat == MTLPixelFormatR16Float && Extent::of(exposure) == Extent{.width = 1U, .height = 1U}), .reason = "exposure is one R16Float texel"},
                {.holds = effect != Effect::between || (frame.interval->seconds > 0.0F && std::isfinite(frame.interval->seconds)), .reason = "the time between two pictures must be positive"}})
            .transform([&] { return key; });
    };
    return present().and_then(described);
}

// --- [EFFECT_CREATION]

auto make_effect(const Key& key, const Building& with) -> std::expected<Made, Failure> {
    return with_form(key.effect, [&]<typename Descriptor, typename Scaler, std::size_t Count>(const Form<Descriptor, Scaler, Count>& form) {
        Descriptor* const descriptor = [Descriptor new];
        std::ranges::for_each(std::views::zip(form.inputs, key.formats), [&](const auto& entry) {
            const auto& [input, format] = entry;
            input.describe(descriptor, format);
        });
        descriptor.outputTextureFormat = key.output;
        descriptor.inputWidth = key.rendered.width;
        descriptor.inputHeight = key.rendered.height;
        descriptor.outputWidth = key.shown.width;
        descriptor.outputHeight = key.shown.height;
        form.describe(descriptor, key, with);
        return required(form.make(descriptor, with), nil, "MetalFX makes no effect between these sizes and formats", Cause::unsupported).transform([&](id effect) {
            return Made{.key = key, .effect = effect};
        });
    });
}

// --- [ENCODING]

struct Target {
    id<MTLTexture> written;
    id<MTLTexture> _Nullable copied;
    id<MTLFence> _Nullable fence;
    id<MTLResidencySet> _Nullable resident;
};

auto target_for(const reconstruction_frame& frame, reconstruction_commands commands, MTLTextureUsage usage, id<MTLDevice> device) -> std::expected<Target, Failure> {
    const id<MTLTexture> output = frame.output;
    const auto own = [&](id<MTLTexture> written) -> std::expected<Target, Failure> {
        const auto held = [&] -> std::expected<Target, Failure> {
            NSError* error = nil;
            const id<MTLFence> fence = frame.fence != nil ? frame.fence : [device newFence];
            const id<MTLResidencySet> made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
            return required(made, error, "the copied output could not be made resident").transform([&](id<MTLResidencySet> set) {
                [set addAllocation:written];
                [set commit];
                return Target{.written = written, .copied = output, .fence = fence, .resident = set};
            });
        };
        return commands == reconstruction_commands_metal4 ? held() : std::expected<Target, Failure>{Target{.written = written, .copied = output, .fence = frame.fence, .resident = nil}};
    };
    return output.storageMode == MTLStorageModePrivate && (output.usage & usage) == usage
               ? std::expected<Target, Failure>{Target{.written = output, .copied = nil, .fence = frame.fence, .resident = nil}}
               : graphics::scheduling::texture(device, {.format = output.pixelFormat, .extent = MTLSizeMake(output.width, output.height, 1U), .usage = usage}).and_then(own);
}

auto copy_output(const Target& target, id<NSObject> commands, reconstruction_commands kind) -> void {
    const auto classic = [&] {
        const id<MTLBlitCommandEncoder> encoder = [static_cast<id<MTLCommandBuffer>>(commands) blitCommandEncoder];
        std::ranges::for_each(filled(target.fence), [&](id<MTLFence> fence) { [encoder waitForFence:fence]; });
        [encoder copyFromTexture:target.written toTexture:target.copied];
        std::ranges::for_each(filled(target.fence), [&](id<MTLFence> fence) { [encoder updateFence:fence]; });
        [encoder endEncoding];
    };
    const auto modern = [&] {
        const id<MTL4ComputeCommandEncoder> encoder = [static_cast<id<MTL4CommandBuffer>>(commands) computeCommandEncoder];
        [encoder waitForFence:target.fence beforeEncoderStages:MTLStageBlit];
        [encoder copyFromTexture:target.written toTexture:target.copied];
        [encoder updateFence:target.fence afterEncoderStages:MTLStageBlit];
        [encoder endEncoding];
    };
    kind == reconstruction_commands_metal4 ? modern() : classic();
}

auto encode_effect(const Made& made, const reconstruction_frame& frame, id<NSObject> commands, id<MTLDevice> device) -> std::expected<NSArray*, Failure> {
    return with_form(made.key.effect, [&]<typename Descriptor, typename Scaler, std::size_t Count>(const Form<Descriptor, Scaler, Count>& form) -> std::expected<NSArray*, Failure> {
        const Scaler scaler = made.effect;
        auto images = form.inputs | std::views::transform([&](const auto& input) { return input.read(frame); });
        const bool usable = std::ranges::all_of(std::views::zip(form.inputs, images), [&](const auto& entry) {
            const auto& [input, image] = entry;
            const auto wanted = input.usage(scaler);
            return image == nil || ((image.usage & wanted) == wanted && !graphics::scheduling::aliases(image, frame.output));
        });
        const auto record = [&](const Target& target) -> NSArray* {
            NSMutableArray* const held = [NSMutableArray arrayWithObject:made.effect];
            const auto keep = [&](id _Nullable object) { std::ranges::for_each(filled(object), [&](id resource) { [held addObject:resource]; }); };
            std::ranges::for_each(std::views::zip(form.inputs, images), [&](const auto& entry) {
                const auto& [input, image] = entry;
                input.bind(scaler, image);
                keep(image);
            });
            std::ranges::for_each(std::array<id, 5>{frame.output, frame.exposure, target.written, target.fence, target.resident}, keep);
            form.configure(scaler, frame, made.key, frame.reset != 0U || !made.started);
            scaler.outputTexture = target.written;
            scaler.fence = target.fence;
            std::ranges::for_each(filled(target.resident), [&](id<MTLResidencySet> set) { [static_cast<id<MTL4CommandBuffer>>(commands) useResidencySet:set]; });
            form.encode(scaler, commands);
            std::ranges::for_each(filled(target.copied), [&](id<MTLTexture>) { copy_output(target, commands, made.key.commands); });
            std::ranges::for_each(form.inputs, [&](const auto& input) { input.bind(scaler, nil); });
            scaler.outputTexture = nil;
            scaler.fence = nil;
            return held;
        };
        return !usable ? failure(Cause::invalid, "a texture of the frame lacks the usage MetalFX asks for, or shares its memory with the output")
                       : target_for(frame, made.key.commands, scaler.outputTextureUsage, device).transform(record);
    });
}
}

// --- [SCALER]

struct reconstruction_scaler {
    id<MTLDevice> _Nonnull device;
    std::mutex turn{};
    id<MTL4Compiler> _Nullable compiler{};
    Slot enlarging{};
    Slot interpolating{};

    auto slot(const Key& key) -> Slot& { return key.effect == Effect::between ? interpolating : enlarging; }

    auto building(const Key& key, bool waits) -> std::expected<Building, Failure> {
        const auto open = [&] {
            NSError* error = nil;
            compiler = compiler != nil ? compiler : [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
            return required(compiler, error, "Metal could not open a compiler for MetalFX");
        };
        const auto shared = [&](const Made& made) {
            return key.effect == Effect::between && made.key.commands == key.commands && made.key.effect != Effect::enlarged
                       ? std::optional{static_cast<id<MTLFXFrameInterpolatableScaler>>(made.effect)}
                       : std::nullopt;
        };
        const auto with = [&](id<MTL4Compiler> _Nullable opened) {
            return Building{.device = device, .compiler = opened, .enlarging = enlarging.current.and_then(shared).value_or(nil), .waits = waits};
        };
        return key.commands == reconstruction_commands_metal4 ? open().transform(with) : std::expected<Building, Failure>{with(nil)};
    }

    auto prepare(const Key& key) -> std::expected<void, Failure> {
        const auto started = [&] -> std::expected<std::optional<Building>, Failure> {
            const std::unique_lock held{turn};
            return slot(key).find(key) ? std::expected<std::optional<Building>, Failure>{} : building(key, true).transform([](Building with) static { return std::optional{with}; });
        };
        return started().and_then([&](const std::optional<Building>& with) -> std::expected<void, Failure> {
            const auto build = [&] {
                return make_effect(key, *with).transform([&](const Made& made) {
                    const std::unique_lock held{turn};
                    slot(key).prepared = made;
                });
            };
            return with ? build() : std::expected<void, Failure>{};
        });
    }

    auto encode(const reconstruction_frame& frame, const Key& key, id<NSObject> commands) -> std::expected<NSArray*, Failure> {
        const std::unique_lock held{turn};
        auto& mine = slot(key);
        const auto found = mine.find(key);
        const auto made = found ? std::expected<Made, Failure>{*found} : building(key, false).and_then([&](const Building& with) { return make_effect(key, with); });
        return made.and_then([&](Made next) {
            return encode_effect(next, frame, commands, device).transform([&](NSArray* resources) {
                next.started = true;
                mine.prepared = mine.prepared.and_then([&](const Made& waiting) { return waiting.key == key ? std::nullopt : std::optional{waiting}; });
                mine.current = std::move(next);
                return resources;
            });
        });
    }
};

// --- [SUPPORT_API]

auto reconstruction_support_read(METAL_OBJECT(MTLDevice) device) noexcept -> reconstruction_support {
    return {
        .enlargement = support_of(Effect::enlarged, device),
        .temporal_enlargement = support_of(Effect::gathered, device),
        .denoised_enlargement = support_of(Effect::denoised, device),
        .interpolation = support_of(Effect::between, device),
        .light_filter = {.metal3 = MPSSupportsMTLDevice(device), .metal4 = 0U, .least_enlargement = 1.0F, .most_enlargement = 1.0F}
    };
}

auto reconstruction_jitter(uint32_t frame, metal_grid_origin color, metal_grid_origin output) noexcept -> packed_float2 {
    constexpr auto inverse = [](this const auto& self, std::uint32_t index, std::uint32_t base) -> float {
        return index == 0U ? 0.0F : (static_cast<float>(index % base) + self(index / base, base)) / static_cast<float>(base);
    };
    constexpr auto samples_per_pixel = 8.0F;
    const auto growth = [](std::uint32_t from, std::uint32_t into) static { return static_cast<float>(std::max(into, 1U)) / static_cast<float>(std::max(from, 1U)); };
    const auto phases = static_cast<std::uint32_t>(std::ceil(samples_per_pixel * std::max(growth(color.x, output.x) * growth(color.y, output.y), 1.0F)));
    const auto index = frame % phases + 1U;
    return {.x = inverse(index, 2U) - 0.5F, .y = inverse(index, 3U) - 0.5F};
}

// --- [SCALER_API]

auto reconstruction_scaler_create(METAL_OBJECT(MTLDevice) device, reconstruction_scaler* _Nullable* _Nonnull scaler, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        *scaler = nullptr;
        return required(static_cast<id<MTLDevice>>(device), nil, "a scaler needs a Metal device", Cause::missing).transform([&](id<MTLDevice> gpu) {
            *scaler = std::make_unique<reconstruction_scaler>(gpu).release();
        });
    });
}

auto reconstruction_scaler_prepare(reconstruction_scaler* scaler, const reconstruction_frame* frame, reconstruction_commands commands, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return key_of(*frame, commands, scaler->device).and_then([&](const Key& key) { return scaler->prepare(key); }); });
}

auto reconstruction_scaler_encode(
    reconstruction_scaler* scaler, const reconstruction_frame* frame, METAL_OBJECT(NSObject) commands, void* _Nullable* _Nullable resources, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] -> std::expected<void, Failure> {
        const bool modern = [commands conformsToProtocol:@protocol(MTL4CommandBuffer)];
        const bool open = modern || ([commands conformsToProtocol:@protocol(MTLCommandBuffer)] && static_cast<id<MTLCommandBuffer>>(commands).status <= MTLCommandBufferStatusEnqueued);
        return !open ? failure(Cause::invalid, "a frame needs a command buffer still open for encoding")
                     : key_of(*frame, modern ? reconstruction_commands_metal4 : reconstruction_commands_metal3, scaler->device)
                           .and_then([&](const Key& key) { return scaler->encode(*frame, key, commands); })
                           .transform([&](NSArray* held) { std::ranges::for_each(borrowed(resources), [&](void* _Nullable& into) { into = (__bridge_retained void*)held; }); });
    });
}

auto reconstruction_scaler_destroy(reconstruction_scaler* _Nullable scaler) noexcept -> void { const std::unique_ptr<reconstruction_scaler> ended{scaler}; }

// --- [COMPOSITION] ---------------------------------------------------------------------

auto reconstruction_interface_resolve(uint64_t expected_digest) noexcept -> const reconstruction_interface* _Nullable {
#define RECONSTRUCTION_ADDRESS(name, ...) .name = reconstruction_##name,
    static constexpr reconstruction_interface functions{RECONSTRUCTION_OPERATIONS(RECONSTRUCTION_ADDRESS)};
#undef RECONSTRUCTION_ADDRESS
    return expected_digest == reconstruction_frames_interface_digest ? &functions : nullptr;
}

#pragma clang assume_nonnull end
