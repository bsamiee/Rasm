#include "frames.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <mutex>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <simd/simd.h>

#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using data::outcomes::Overloaded;
using graphics::scheduling::aliases;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Extent;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::grants;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::valid;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Effect : std::uint8_t { spatial, temporal, denoised, interpolated };

enum class Resolution : std::uint8_t { render, motion, output, texel };

constexpr auto effect_count = std::to_underlying(Effect::interpolated) + 1UZ;
constexpr auto most_inputs = 12UZ;

struct Limits {
    float least{1.0F};
    float most{std::numeric_limits<float>::infinity()};
};

struct Key {
    Effect effect;
    reconstruction_commands commands;
    Extent rendered;
    Extent shown;
    std::array<MTLPixelFormat, most_inputs> formats{};
    MTLPixelFormat output;
    MTLFXSpatialScalerColorProcessingMode mode{};
    bool jittered_motion{};
    bool enlarged_motion{};
    bool resizes{};
    bool auto_exposure{};

    auto operator==(const Key&) const noexcept -> bool = default;
};

struct Copy {
    id<MTLTexture> from;
    id<MTLTexture> into;

    auto copied() const -> bool { return from != into; }
};

struct Command_buffer {
    std::variant<id<MTLCommandBuffer>, id<MTL4CommandBuffer>> held;

    static auto open(id<NSObject> _Nullable raw, id<MTLDevice> device, id<MTLFence> _Nullable fence, bool takes_resources) -> std::expected<Command_buffer, Failure> {
        const auto classic = static_cast<id<MTLCommandBuffer>>(raw);
        const auto modern = static_cast<id<MTL4CommandBuffer>>(raw);
        const bool is_metal4 = [raw conformsToProtocol:@protocol(MTL4CommandBuffer)];
        const bool ready = is_metal4 || ([raw conformsToProtocol:@protocol(MTLCommandBuffer)] && classic.status <= MTLCommandBufferStatusEnqueued);
        return valid({{.holds = ready, .reason = "must be a command buffer still open for encoding", .control = "commands"},
                         {.holds = !ready || (is_metal4 ? modern.device : classic.device) == device, .reason = "belongs to another device", .control = "commands"},
                         {.holds = fence == nil || fence.device == device, .reason = "belongs to another device", .control = "fence"},
                         {.holds = !is_metal4 || takes_resources, .cause = Cause::missing, .reason = "must be taken, as a Metal 4 command buffer keeps nothing alive", .control = "resources"}})
            .transform([&] { return is_metal4 ? Command_buffer{.held = modern} : Command_buffer{.held = classic}; });
    }

    auto kind() const -> reconstruction_commands {
        return held.visit(Overloaded{[](id<MTLCommandBuffer>) static { return reconstruction_commands_metal3; }, [](id<MTL4CommandBuffer>) static { return reconstruction_commands_metal4; }});
    }

    auto use(id<MTLResidencySet> resident) const -> void {
        held.visit([resident](auto commands) { [commands useResidencySet:resident]; });
    }

    auto retain(NSArray* resources) const -> NSArray* {
        held.visit(Overloaded{
            [resources](id<MTLCommandBuffer> commands) {
                [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
                    static_cast<void>(resources);
                }];
            },
            [](id<MTL4CommandBuffer>) static {}
        });
        return resources;
    }

    auto copy(std::ranges::forward_range auto pairs, id<MTLFence> _Nullable before, id<MTLFence> _Nullable after) const -> std::expected<void, Failure> {
        auto copies = pairs | std::views::filter(&Copy::copied);
        const auto transfer = [&](auto encoder, auto wait, auto update) {
            std::ranges::for_each(filled(before), wait);
            std::ranges::for_each(copies, [&](const Copy& pair) {
                const auto size = MTLSizeMake(pair.from.width, pair.from.height, 1U);
                const auto origin = MTLOriginMake(0U, 0U, 0U);
                [encoder copyFromTexture:pair.from
                             sourceSlice:0U
                             sourceLevel:0U
                            sourceOrigin:origin
                              sourceSize:size
                               toTexture:pair.into
                        destinationSlice:0U
                        destinationLevel:0U
                       destinationOrigin:origin];
            });
            std::ranges::for_each(filled(after), update);
        };
        const auto run = Overloaded{
            [&](id<MTLCommandBuffer> commands) {
                return required([commands blitCommandEncoder], "Metal cannot open a blit encoder for frame copies").transform([&](id<MTLBlitCommandEncoder> encoder) {
                    transfer(encoder, [&](id<MTLFence> sync) { [encoder waitForFence:sync]; }, [&](id<MTLFence> sync) { [encoder updateFence:sync]; });
                    [encoder endEncoding];
                });
            },
            [&](id<MTL4CommandBuffer> commands) {
                return required([commands computeCommandEncoder], "Metal cannot open a compute encoder for frame copies").transform([&](id<MTL4ComputeCommandEncoder> encoder) {
                    [encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                    transfer(
                        encoder,
                        [&](id<MTLFence> sync) { [encoder waitForFence:sync beforeEncoderStages:MTLStageBlit]; },
                        [&](id<MTLFence> sync) { [encoder updateFence:sync afterEncoderStages:MTLStageBlit]; });
                    [encoder barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                    [encoder endEncoding];
                });
            }
        };
        return copies.empty() ? std::expected<void, Failure>{} : held.visit(run);
    }

    template <typename Classic, typename Modern>
    auto encode(id effect) const -> void {
        held.visit(Overloaded{
            [effect](id<MTLCommandBuffer> commands) { [static_cast<Classic>(effect) encodeToCommandBuffer:commands]; },
            [effect](id<MTL4CommandBuffer> commands) { [static_cast<Modern>(effect) encodeToCommandBuffer:commands]; }
        });
    }
};

struct Made {
    Key key;
    id effect;
    id<MTLResidencySet> _Nullable resident{};
    id<MTLFence> _Nullable staging{};
    id _Nullable scaler{};
    std::array<id<MTLTexture> _Nullable, most_inputs + 1UZ> copies{};
    std::optional<bool> falling{};
    bool uncommitted{};

    auto serves(const Key& wanted, id _Nullable joined) const -> bool { return key == wanted && scaler == joined; }

    auto moves() const -> bool { return key.effect != Effect::spatial; }

    auto promotion(std::optional<std::size_t> position) [[clang::lifetimebound]] -> std::optional<Made&> { return position == 0UZ && falling ? std::nullopt : std::optional<Made&>{*this}; }

    auto stage(std::size_t place, id<MTLDevice> device, id<MTLTexture> image, MTLTextureUsage usage, bool direct) -> std::expected<id<MTLTexture>, Failure> {
        const id<MTLTexture> kept = copies[place];
        const auto keep = [&](id<MTLTexture> fresh) {
            NSError* error = nil;
            const id<MTLResidencySet> made = resident != nil ? resident : [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
            return required(made, error, "the copies of a frame could not be made resident").transform([&](id<MTLResidencySet> set) {
                [set addAllocation:fresh];
                resident = set;
                copies[place] = fresh;
                uncommitted = true;
                return fresh;
            });
        };
        return direct || kept != nil
                   ? std::expected<id<MTLTexture>, Failure>{direct ? image : kept}
                   : graphics::scheduling::texture({.device = device}, {.format = image.pixelFormat, .extent = MTLSizeMake(image.width, image.height, 1U), .usage = usage}).and_then(keep);
    }

    auto attach_resident(const Command_buffer& commands, bool staged) -> id<MTLResidencySet> _Nullable {
        const id<MTLResidencySet> active = staged ? resident : nil;
        std::ranges::for_each(filled(active), [&](id<MTLResidencySet> set) {
            [uncommitted ? set : nil commit];
            uncommitted = false;
            commands.use(set);
        });
        return active;
    }
};

struct Slot {
    static constexpr auto capacity = 8UZ;
    std::vector<Made> effects{};

    Slot() { effects.reserve(capacity + 1UZ); }

    auto find(const Key& key, id _Nullable joined) const -> std::optional<std::size_t> {
        const auto match = std::ranges::find_if(effects, [&](const Made& made) { return made.serves(key, joined); });
        return match != effects.end() ? std::optional{static_cast<std::size_t>(match - effects.begin())} : std::nullopt;
    }

    auto place(Made made, std::optional<std::size_t> at = std::nullopt) -> void {
        std::ranges::for_each(at, [&](std::size_t index) { effects.erase(effects.begin() + static_cast<std::ptrdiff_t>(index)); });
        auto next = made.falling || !find(made.key, made.scaler) ? std::optional{std::move(made)} : std::nullopt;
        std::erase_if(effects, [&](const Made& held) { return next && (held.serves(next->key, next->scaler) || (held.moves() && held.falling.has_value() == next->falling.has_value())); });
        effects.insert_range(effects.begin(), next | std::views::as_rvalue);
        effects.erase(effects.begin() + static_cast<std::ptrdiff_t>(std::min(effects.size(), capacity)), effects.end());
    }
};

struct Building {
    id<MTLDevice> device;
    id<MTL4Compiler> _Nullable compiler;
    id<MTLFXFrameInterpolatableScaler> _Nullable scaler;
    bool waits;
};

template <typename Descriptor, typename Scaler>
struct Input {
    std::string_view field;
    bool needed{};
    Resolution resolution{};
    id<MTLTexture> _Nullable (*read)(const reconstruction_frame&){};
    void (*describe)(Descriptor*, MTLPixelFormat){};
    MTLTextureUsage (*usage)(Scaler){};
    void (*bind)(Scaler, id<MTLTexture> _Nullable){};
};

template <typename Descriptor, typename Scaler, std::size_t Count>
struct Form {
    std::string_view asked;
    std::array<Input<Descriptor, Scaler>, Count> inputs;
    Limits (*limits)(id<MTLDevice>){unlimited};
    void (*describe)(Descriptor*, const Key&, const Building&){};
    void (*configure)(Scaler, const reconstruction_frame&, const Key&, bool){};
    id _Nullable (*make)(Descriptor*, const Building&){};
    void (*encode)(id, const Command_buffer&){};

    static auto unlimited(id<MTLDevice>) -> Limits { return {}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAMERA]

auto matrix(const packed_float4x4& columns) -> simd_float4x4 { return std::bit_cast<simd_float4x4>(columns); }

auto falls(const shading_camera_depth& depth) -> bool { return (depth.scale > 0.0F) == (depth.reciprocal != 0U); }

// --- [FORMS]

constexpr auto factor_of(float stated) -> float { return stated != 0.0F ? stated : 1.0F; }

auto content_of(const reconstruction_frame& frame, Extent whole) -> Extent {
    const auto [x, y, width, height] = frame.content;
    return width != 0U ? Extent{.width = width, .height = height} : whole;
}

auto vectors_of(const reconstruction_frame& frame) -> shading_motion_field { return frame.vectors.span != 0.0F ? frame.vectors : shading_motion_field_displacement(-1.0F); }

constexpr auto place_frame = [](auto scaler, const reconstruction_frame& frame, const Key& key) static {
    const auto vectors = vectors_of(frame);
    const auto stored = Extent::of(frame.motion);
    scaler.jitterOffsetX = frame.view.jitter.x;
    scaler.jitterOffsetY = frame.view.jitter.y;
    scaler.motionVectorScaleX = vectors.across.x * static_cast<float>(key.rendered.width) / static_cast<float>(stored.width);
    scaler.motionVectorScaleY = vectors.down.y * static_cast<float>(key.rendered.height) / static_cast<float>(stored.height);
    scaler.depthReversed = falls(frame.view.depth);
};

constexpr auto place_view = [](auto scaler, const reconstruction_frame& frame, const Key& key, bool restarts) static {
    const auto matrices = shading_camera_matrices_of(frame.view);
    place_frame(scaler, frame, key);
    scaler.worldToViewMatrix = matrix(matrices.world_to_view);
    scaler.viewToClipMatrix = matrix(matrices.view_to_clip);
    scaler.shouldResetHistory = restarts;
};

template <typename Descriptor>
auto limits_of(id<MTLDevice> device) -> Limits {
    return {.least = [Descriptor supportedInputContentMinScaleForDevice:device], .most = [Descriptor supportedInputContentMaxScaleForDevice:device]};
}

constexpr auto shader_read = [](auto) static -> MTLTextureUsage { return MTLTextureUsageShaderRead; };

#define WANTED(member) [](auto scaler) static -> MTLTextureUsage { return scaler.member##TextureUsage; }

#define BINDING(size, need, path, property, wanted, described) \
    {.field = #path, \
        .needed = (need), \
        .resolution = Resolution::size, \
        .read = [](const reconstruction_frame& frame) static { return static_cast<id<MTLTexture>>(frame.path); }, \
        .describe = (described), \
        .usage = (wanted), \
        .bind = [](auto scaler, id<MTLTexture> _Nullable image) static { scaler.property = image; }}

#define NEEDED(size, member, path) BINDING(size, true, path, member##Texture, WANTED(member), [](auto descriptor, MTLPixelFormat format) static { descriptor.member##TextureFormat = format; })

#define OPTIONAL(size, member, path) \
    BINDING(size, false, path, member##Texture, WANTED(member), [](auto descriptor, MTLPixelFormat format) static { \
        descriptor.member##TextureFormat = format; \
        descriptor.member##TextureEnabled = format != MTLPixelFormatInvalid; \
    })

#define EXPOSURE BINDING(texel, false, exposure, exposureTexture, shader_read, [](auto, MTLPixelFormat) static {})

#define MADE(name) \
    .make = \
        [](MTLFX##name##Descriptor* descriptor, const Building& with) static { \
            const id<MTL4Compiler> compiler = with.compiler; \
            return compiler != nil ? static_cast<id>([descriptor new##name##WithDevice:with.device compiler:compiler]) : static_cast<id>([descriptor new##name##WithDevice:with.device]); \
        }, \
    .encode = [](id effect, const Command_buffer& commands) static { commands.encode<id<MTLFX##name>, id<MTL4FX##name>>(effect); }

constexpr Form<MTLFXSpatialScalerDescriptor, id<MTLFXSpatialScalerBase>, 1UZ> spatial_form{
    .asked = "color",
    .inputs = {{NEEDED(render, color, color)}},
    .describe = [](MTLFXSpatialScalerDescriptor* descriptor, const Key& key, const Building&) static { descriptor.colorProcessingMode = key.mode; },
    .configure =
        [](id<MTLFXSpatialScalerBase> scaler, const reconstruction_frame& frame, const Key& key, bool) static {
            const auto content = content_of(frame, key.rendered);
            scaler.inputContentWidth = content.width;
            scaler.inputContentHeight = content.height;
        },
    MADE(SpatialScaler)
};

constexpr Form<MTLFXTemporalScalerDescriptor, id<MTLFXTemporalScalerBase>, 5UZ> temporal_form{
    .asked = "motion",
    .inputs = {{NEEDED(render, color, color), NEEDED(render, depth, depth), NEEDED(motion, motion, motion), OPTIONAL(render, reactiveMask, reactive), EXPOSURE}},
    .limits = limits_of<MTLFXTemporalScalerDescriptor>,
    .describe =
        [](MTLFXTemporalScalerDescriptor* descriptor, const Key& key, const Building& with) static {
            const auto [least, most] = key.resizes ? limits_of<MTLFXTemporalScalerDescriptor>(with.device) : Limits{.least = descriptor.inputContentMinScale, .most = descriptor.inputContentMaxScale};
            descriptor.requiresSynchronousInitialization = with.waits;
            descriptor.autoExposureEnabled = key.auto_exposure;
            descriptor.jitteredMotionVectorsEnabled = key.jittered_motion;
            descriptor.outputResolutionMotionVectorsEnabled = key.enlarged_motion;
            descriptor.inputContentPropertiesEnabled = key.resizes;
            descriptor.inputContentMinScale = least;
            descriptor.inputContentMaxScale = most;
        },
    .configure =
        [](id<MTLFXTemporalScalerBase> scaler, const reconstruction_frame& frame, const Key& key, bool restarts) static {
            const auto content = content_of(frame, key.rendered);
            const auto [x, y, width, height] = frame.content;
            place_frame(scaler, frame, key);
            scaler.reset = restarts;
            scaler.inputContentWidth = content.width;
            scaler.inputContentHeight = content.height;
            scaler.colorContentOffsetX = scaler.depthContentOffsetX = x;
            scaler.colorContentOffsetY = scaler.depthContentOffsetY = y;
            scaler.motionContentOffsetX = key.enlarged_motion ? 0U : x;
            scaler.motionContentOffsetY = key.enlarged_motion ? 0U : y;
            scaler.reactiveMaskContentOffsetX = frame.reactive != nil ? x : 0U;
            scaler.reactiveMaskContentOffsetY = frame.reactive != nil ? y : 0U;
            scaler.preExposure = factor_of(frame.pre_exposure);
        },
    MADE(TemporalScaler)
};

constexpr Form<MTLFXTemporalDenoisedScalerDescriptor, id<MTLFXTemporalDenoisedScalerBase>, most_inputs> denoised_form{
    .asked = "guides",
    .inputs =
        {{NEEDED(render, color, color),
            NEEDED(render, depth, depth),
            NEEDED(render, motion, motion),
            NEEDED(render, diffuseAlbedo, guides->diffuse_albedo),
            NEEDED(render, specularAlbedo, guides->specular_albedo),
            NEEDED(render, normal, guides->normal),
            NEEDED(render, roughness, guides->roughness),
            OPTIONAL(render, specularHitDistance, guides->reflections),
            OPTIONAL(render, denoiseStrengthMask, guides->strength),
            OPTIONAL(render, transparencyOverlay, guides->overlay),
            OPTIONAL(render, reactiveMask, reactive),
            EXPOSURE}},
    .limits = limits_of<MTLFXTemporalDenoisedScalerDescriptor>,
    .describe =
        [](MTLFXTemporalDenoisedScalerDescriptor* descriptor, const Key& key, const Building& with) static {
            descriptor.requiresSynchronousInitialization = with.waits;
            descriptor.autoExposureEnabled = key.auto_exposure;
        },
    .configure =
        [](id<MTLFXTemporalDenoisedScalerBase> scaler, const reconstruction_frame& frame, const Key& key, bool restarts) static {
            place_view(scaler, frame, key, restarts);
            scaler.preExposure = factor_of(frame.pre_exposure);
        },
    MADE(TemporalDenoisedScaler)
};

constexpr Form<MTLFXFrameInterpolatorDescriptor, id<MTLFXFrameInterpolatorBase>, 6UZ> interpolated_form{
    .asked = "interval",
    .inputs =
        {{NEEDED(output, color, color),
            NEEDED(render, depth, depth),
            NEEDED(render, motion, motion),
            BINDING(output, false, interval->overlay, uiTexture, WANTED(ui), [](auto descriptor, MTLPixelFormat format) static { descriptor.uiTextureFormat = format; }),
            BINDING(output,
                false,
                interval->previous,
                prevColorTexture,
                WANTED(color),
                [](auto descriptor, MTLPixelFormat format) static { descriptor.requiresPrevColorTexture = format != MTLPixelFormatInvalid; }),
            BINDING(output,
                false,
                interval->distortion,
                distortionTexture,
                shader_read,
                [](auto descriptor, MTLPixelFormat format) static { descriptor.distortionTextureEnabled = format != MTLPixelFormatInvalid; })}},
    .describe = [](MTLFXFrameInterpolatorDescriptor* descriptor, const Key&, const Building& with) static { descriptor.scaler = with.scaler; },
    .configure =
        [](id<MTLFXFrameInterpolatorBase> scaler, const reconstruction_frame& frame, const Key& key, bool restarts) static {
            const auto content = content_of(frame, key.rendered);
            const auto& depth = frame.view.depth;
            const auto size = frame.view.camera.lens.size;
            const auto distance = [&](float stored) {
                const auto line = depth.scale * stored + depth.offset;
                const auto along = std::abs(depth.reciprocal != 0U ? 1.0F / line : line);
                return std::isfinite(along) ? along : std::numeric_limits<float>::max();
            };
            const auto front = falls(depth) ? 1.0F : 0.0F;
            constexpr auto degrees = 180.0F / std::numbers::pi_v<float>;
            place_view(scaler, frame, key, restarts);
            scaler.contentWidth = content.width;
            scaler.contentHeight = content.height;
            scaler.depthContentOffsetX = scaler.motionContentOffsetX = frame.content.x;
            scaler.depthContentOffsetY = scaler.motionContentOffsetY = frame.content.y;
            scaler.distortionWidth = key.shown.width;
            scaler.distortionHeight = key.shown.height;
            scaler.deltaTime = frame.interval->seconds;
            scaler.nearPlane = distance(front);
            scaler.farPlane = distance(1.0F - front);
            scaler.fieldOfView = frame.view.camera.lens.kind == shading_camera_projection_rectilinear ? 2.0F * degrees * std::atan(0.5F * size.y) : 0.0F;
            scaler.aspectRatio = size.x / size.y;
            scaler.uiTextureComposited = frame.interval->overlay_composited != 0U;
        },
    MADE(FrameInterpolator)
};

#undef MADE
#undef EXPOSURE
#undef OPTIONAL
#undef NEEDED
#undef BINDING
#undef WANTED

auto with_form(Effect effect, auto visit) {
    switch (effect) {
    case Effect::spatial:
        return visit(spatial_form);
    case Effect::temporal:
        return visit(temporal_form);
    case Effect::denoised:
        return visit(denoised_form);
    case Effect::interpolated:
        return visit(interpolated_form);
    }
    std::unreachable();
}

// --- [SUPPORT]

auto support_of(Effect effect, id<MTLDevice> device) -> reconstruction_effect_support {
    return with_form(effect, [&]<typename Descriptor, typename Scaler, std::size_t Count>(const Form<Descriptor, Scaler, Count>& form) {
        const auto [least, most] = form.limits(device);
        return reconstruction_effect_support{
            .metal3 = [Descriptor supportsDevice:device] ? 1U : 0U, .metal4 = [Descriptor supportsMetal4FX:device] ? 1U : 0U, .least_enlargement = least, .most_enlargement = most
        };
    });
}

auto supports_of(id<MTLDevice> device) -> std::array<reconstruction_effect_support, effect_count> {
    return {support_of(Effect::spatial, device), support_of(Effect::temporal, device), support_of(Effect::denoised, device), support_of(Effect::interpolated, device)};
}

// --- [FRAME_DECODING]

auto effect_of(const reconstruction_frame& frame) -> Effect {
    return frame.interval != nullptr ? Effect::interpolated : frame.guides != nullptr ? Effect::denoised : frame.motion != nil ? Effect::temporal : Effect::spatial;
}

auto same_shape(Extent one, Extent other) -> bool {
    const auto across = one.height * other.width;
    const auto over = one.width * other.height;
    return std::max(across, over) - std::min(across, over) < std::max(other.width, other.height);
}

constexpr auto mode_of(reconstruction_color_mode mode) -> MTLFXSpatialScalerColorProcessingMode {
    switch (mode) {
    case reconstruction_color_mode_perceptual:
        return MTLFXSpatialScalerColorProcessingModePerceptual;
    case reconstruction_color_mode_linear:
        return MTLFXSpatialScalerColorProcessingModeLinear;
    case reconstruction_color_mode_hdr:
        return MTLFXSpatialScalerColorProcessingModeHDR;
    }
    std::unreachable();
}

auto key_of(const reconstruction_frame& frame, reconstruction_commands commands, id<MTLDevice> device, const std::array<reconstruction_effect_support, effect_count>& supports)
    -> std::expected<Key, Failure> {
    const auto effect = effect_of(frame);
    const auto& support = supports[std::to_underlying(effect)];
    const id<MTLTexture> output = frame.output;
    const id<MTLTexture> exposure = frame.exposure;
    const auto shown = Extent::of(output);
    const auto rendered = Extent::of(effect == Effect::interpolated ? frame.depth : frame.color);
    const auto moved = Extent::of(frame.motion);
    const auto region = frame.content;
    const auto content = content_of(frame, rendered);
    const bool enlarged_motion = effect == Effect::temporal && moved != rendered && moved == shown;
    const bool resizes = effect == Effect::temporal && region.width != 0U;
    const std::array sizes{rendered, enlarged_motion ? shown : rendered, shown, Extent{.width = 1U, .height = 1U}};
    return with_form(effect, [&](const auto& form) {
        const auto runs = [&] {
            const auto usable = commands == reconstruction_commands_metal4 ? support.metal4 : support.metal3;
            return valid(
                {{.holds = commands <= reconstruction_commands_metal4, .reason = "names no command buffer type", .control = "commands"},
                    {.holds = usable != 0U, .cause = Cause::unsupported, .reason = "cannot be served, as the device lacks its MetalFX effect for these commands", .control = form.asked}});
        };
        std::array<MTLPixelFormat, most_inputs> formats{};
        const auto fits = [&] {
            return each(std::views::zip(form.inputs, formats), [&](const auto& entry) {
                const auto& [input, format] = entry;
                const id<MTLTexture> image = input.read(frame);
                format = image.pixelFormat;
                return sizes[std::to_underlying(input.resolution)].accepts(image, device, input.field, input.needed);
            });
        };
        const auto arranged = [&] {
            const auto within = [&](NSUInteger shorter, NSUInteger longer) {
                const auto growth = static_cast<float>(longer) / static_cast<float>(shorter);
                return growth >= support.least_enlargement && growth <= support.most_enlargement;
            };
            return valid(
                {{.holds = (region.width == 0U) == (region.height == 0U) && content.width <= rendered.width && content.height <= rendered.height && region.x <= rendered.width - content.width
                           && region.y <= rendered.height - content.height,
                     .reason = "reaches past the textures it lies in",
                     .control = "content"},
                    {.holds = effect != Effect::denoised || content == rendered, .reason = "must cover its textures where noise guides are given", .control = "content"},
                    {.holds = effect != Effect::spatial || (region.x == 0U && region.y == 0U), .reason = "must begin at the first pixel of a picture without motion", .control = "content"},
                    {.holds = !resizes || same_shape(content, shown), .reason = "must have the shape of the output, as its history is kept across sizes", .control = "content"},
                    {.holds = within(content.width, shown.width) && within(content.height, shown.height),
                        .reason = "enlarges the picture past the limits of the device, within which reconstruction_render_size stays",
                        .control = "output"},
                    {.holds = exposure == nil || exposure.pixelFormat == MTLPixelFormatR16Float, .reason = "must hold its texel as R16Float", .control = "exposure"},
                    {.holds = frame.color_mode <= reconstruction_color_mode_hdr, .reason = "names no encoding", .control = "color_mode"},
                    {.holds = frame.motion_jittered == 0U || effect == Effect::temporal,
                        .reason = "must be 0 beside noise guides or an interval, where MetalFX takes motion free of jitter",
                        .control = "motion_jittered"}});
        };
        return runs().and_then([&] { return shown.accepts(output, device, "output"); }).and_then(fits).and_then(arranged).transform([&] {
            return Key{
                .effect = effect,
                .commands = commands,
                .rendered = rendered,
                .shown = shown,
                .formats = formats,
                .output = output.pixelFormat,
                .mode = mode_of(effect == Effect::spatial ? frame.color_mode : reconstruction_color_mode_perceptual),
                .jittered_motion = frame.motion_jittered != 0U,
                .enlarged_motion = enlarged_motion,
                .resizes = resizes,
                .auto_exposure = frame.exposed == 0U && exposure == nil && (effect == Effect::temporal || effect == Effect::denoised)
            };
        });
    });
}

auto check_values(const reconstruction_frame& frame, Effect effect) -> std::expected<void, Failure> {
    const bool moving = effect != Effect::spatial;
    const bool projected = effect == Effect::denoised || effect == Effect::interpolated;
    const auto matrices = projected ? shading_camera_matrices_of(frame.view) : shading_camera_matrices{};
    const auto vectors = vectors_of(frame);
    const auto finite = [](packed_float2 pair) static { return std::isfinite(pair.x) && std::isfinite(pair.y); };
    const auto inverts = [](const packed_float4x4& transform) static {
        const auto volume = simd_determinant(matrix(transform));
        return std::isfinite(volume) && volume != 0.0F;
    };
    return valid(
        {{.holds = !moving || finite(frame.view.jitter), .reason = "must be finite", .control = "view.jitter"},
            {.holds = !moving || shading_camera_codes_depth(frame.view.depth), .reason = "must state how depth is stored", .control = "view.depth"},
            {.holds = !moving
                      || (vectors.span < 0.0F && std::isfinite(vectors.span) && vectors.moment == 0.0F && vectors.across.y == 0.0F && vectors.down.x == 0.0F
                          && finite(packed_float2{vectors.across.x, vectors.down.y})),
                .reason = "must lead from this frame to the one before, along the sides of the picture",
                .control = "vectors"},
            {.holds = !moving || (frame.pre_exposure >= 0.0F && std::isfinite(frame.pre_exposure)), .reason = "must be positive, or 0 for none", .control = "pre_exposure"},
            {.holds = !projected || (matrices.exact != 0U && matrices.stores_depth != 0U),
                .cause = Cause::unsupported,
                .reason = "has a lens or a coding of depth no matrix can state",
                .control = "view"},
            {.holds = !projected || inverts(matrices.world_to_view), .reason = "must have an inverse", .control = "view.camera.view_to_world"},
            {.holds = !projected || inverts(matrices.view_to_clip), .reason = "must show a window of some size", .control = "view.camera.lens"},
            {.holds = effect != Effect::interpolated || (frame.interval->seconds > 0.0F && std::isfinite(frame.interval->seconds)), .reason = "must be positive", .control = "interval->seconds"}});
}

// --- [EFFECTS]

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
            return Made{.key = key, .effect = effect, .scaler = with.scaler};
        });
    });
}

auto encode_frame(Made& made, const reconstruction_frame& frame, const Command_buffer& commands, id<MTLDevice> device, bool restarts) -> std::expected<NSArray*, Failure> {
    return with_form(made.key.effect, [&]<typename Descriptor, typename Scaler, std::size_t Count>(const Form<Descriptor, Scaler, Count>& form) -> std::expected<NSArray*, Failure> {
        const Scaler scaler = made.effect;
        const id<MTLTexture> output = frame.output;
        std::array<std::optional<Copy>, Count> inputs{};
        const auto supplied = inputs | std::views::join;
        const auto bound = [&](const auto& entry) -> std::expected<void, Failure> {
            const auto& [index, input] = entry;
            const auto place = static_cast<std::size_t>(index);
            const auto stage = [&](id<MTLTexture> image) {
                const auto usage = input.usage(scaler);
                return made.stage(place, device, image, usage, grants(image, usage)).transform([&](id<MTLTexture> used) { inputs[place] = Copy{.from = image, .into = used}; });
            };
            return filled(input.read(frame)).transform(stage).value_or(std::expected<void, Failure>{});
        };
        const auto targeted = [&] {
            const auto usage = scaler.outputTextureUsage;
            const bool direct = output.storageMode == MTLStorageModePrivate && grants(output, usage) && std::ranges::none_of(supplied, [&](const Copy& input) { return aliases(input.into, output); });
            return made.stage(most_inputs, device, output, usage, direct);
        };
        const auto record = [&](id<MTLTexture> drawn) {
            const Copy target{.from = drawn, .into = output};
            const bool staged = std::ranges::any_of(supplied, &Copy::copied);
            const id<MTLResidencySet> resident = made.attach_resident(commands, target.copied() || staged);
            const bool internal = frame.fence == nil && staged && made.key.commands == reconstruction_commands_metal4;
            made.staging = internal && made.staging == nil ? [device newFence] : made.staging;
            const id<MTLFence> _Nullable fence = internal ? made.staging : frame.fence;
            const auto bind = [&](bool active) {
                std::ranges::for_each(std::views::zip(form.inputs, inputs), [&](const auto& entry) {
                    const auto& [input, given] = entry;
                    input.bind(scaler, active && given ? given->into : nil);
                });
                scaler.outputTexture = active ? target.from : nil;
                scaler.fence = active ? fence : nil;
            };
            const auto keep = [&] -> NSArray* {
                NSMutableArray* const held = [NSMutableArray arrayWithObject:made.effect];
                const auto add = [&](id _Nullable object) { std::ranges::for_each(filled(object), [&](id resource) { [held addObject:resource]; }); };
                std::ranges::for_each(std::array<id _Nullable, 3>{made.scaler, resident, fence}, add);
                std::ranges::for_each(std::views::concat(supplied, std::span{&target, 1UZ}), [&](const Copy& pair) {
                    add(pair.from);
                    add(pair.copied() ? pair.into : nil);
                });
                return commands.retain(held);
            };
            const auto encode = [&] {
                const auto encoded = contain([&] -> std::expected<void, Failure> {
                    bind(true);
                    form.configure(scaler, frame, made.key, restarts);
                    made.falling.reset();
                    form.encode(scaler, commands);
                    return {};
                });
                bind(false);
                return encoded.and_then([&] { return commands.copy(std::span{&target, 1UZ}, fence, fence); }).transform(keep);
            };
            return valid({{.holds = !internal || fence != nil, .cause = Cause::out_of_memory, .reason = "Metal cannot allocate the frame staging fence"}})
                .and_then([&] { return commands.copy(supplied, frame.fence, fence); })
                .and_then(encode);
        };
        return each(std::views::enumerate(form.inputs), bound).and_then(targeted).and_then(record);
    });
}

}

// --- [SCALING]

auto reconstruction_support_read(METAL_OBJECT(MTLDevice) device) noexcept -> reconstruction_support { return std::bit_cast<reconstruction_support>(supports_of(device)); }

auto reconstruction_render_size(METAL_OBJECT(MTLDevice) device, reconstruction_size output, float enlargement) noexcept -> reconstruction_size {
    const std::array supports{support_of(Effect::temporal, device), support_of(Effect::denoised, device)};
    const auto [least, most] = std::ranges::fold_left(supports, Limits{}, [](Limits held, const reconstruction_effect_support& support) static {
        const bool usable = support.metal3 != 0U || support.metal4 != 0U;
        return usable ? Limits{.least = std::max(held.least, support.least_enlargement), .most = std::min(held.most, support.most_enlargement)} : held;
    });
    const auto growth = static_cast<double>(std::fmin(std::fmax(enlargement, least), most));
    const auto side = [&](std::uint32_t length) { return static_cast<std::uint32_t>(std::ceil(static_cast<double>(length) / growth)); };
    return {.width = side(output.width), .height = side(output.height)};
}

auto reconstruction_jitter(uint32_t frame) noexcept -> packed_float2 {
    constexpr auto inverse = [](this const auto& self, std::uint64_t index, std::uint32_t base) -> float {
        return index == 0U ? 0.0F : (static_cast<float>(index % base) + self(index / base, base)) / static_cast<float>(base);
    };
    const auto index = std::uint64_t{frame} + 1U;
    return {inverse(index, 2U) - 0.5F, inverse(index, 3U) - 0.5F};
}

// --- [SCALER]

struct reconstruction_scaler {
    id<MTLDevice> _Nonnull device;
    std::array<reconstruction_effect_support, effect_count> supports;
    std::mutex turn{};
    id<MTL4Compiler> _Nullable compiler{};
    Slot enlarging{};
    Slot interpolating{};
    std::uint32_t unfollowed{};

    auto slot(const Key& key) -> Slot& { return key.effect == Effect::interpolated ? interpolating : enlarging; }

    auto joined(const Key& key, bool ahead) const -> id<MTLFXFrameInterpolatableScaler> _Nullable {
        const auto shares = [&](bool started) {
            return data::outcomes::find(enlarging.effects, [&, started](const Made& made) {
                return made.moves() && made.falling.has_value() == started && made.key.commands == key.commands && made.key.rendered == key.rendered && made.key.shown == key.shown;
            });
        };
        const auto next = key.effect == Effect::interpolated ? (ahead ? shares(false) : std::nullopt).or_else([&] { return shares(true); }) : std::nullopt;
        return next ? static_cast<id<MTLFXFrameInterpolatableScaler>>(next->effect) : nil;
    }

    auto building(const Key& key, id<MTLFXFrameInterpolatableScaler> _Nullable scaler, bool waits) -> std::expected<Building, Failure> {
        const auto open = [&] {
            NSError* error = nil;
            compiler = compiler != nil ? compiler : [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
            return required(compiler, error, "Metal could not open a compiler for MetalFX");
        };
        const auto with = [&](id<MTL4Compiler> _Nullable opened) { return Building{.device = device, .compiler = opened, .scaler = scaler, .waits = waits}; };
        return key.commands == reconstruction_commands_metal4 ? open().transform(with) : std::expected<Building, Failure>{with(nil)};
    }

    auto prepare(const Key& key) -> std::expected<void, Failure> {
        const auto started = [&] -> std::expected<std::optional<Building>, Failure> {
            const std::scoped_lock held{turn};
            const auto scaler = joined(key, true);
            return slot(key).find(key, scaler) ? std::expected<std::optional<Building>, Failure>{}
                                               : building(key, scaler, true).transform([](const Building& with) static { return std::optional{with}; });
        };
        const auto keep = [&](Made made) {
            const std::scoped_lock held{turn};
            slot(key).place(std::move(made));
        };
        return started().and_then([&](const std::optional<Building>& with) {
            return with.transform([&](const Building& build) { return make_effect(key, build).transform(keep); }).value_or(std::expected<void, Failure>{});
        });
    }

    auto encode(const reconstruction_frame& frame, const Key& key, const Command_buffer& commands) -> std::expected<NSArray*, Failure> {
        const std::scoped_lock held{turn};
        const bool interpolates = key.effect == Effect::interpolated;
        const bool falling = falls(frame.view.depth);
        const auto scaler = joined(key, false);
        auto& cache = slot(key);
        const auto record = [&](Made& next, std::optional<std::size_t> placed) {
            const auto promotion = next.promotion(placed);
            const bool restarts = frame.reset != 0U || next.falling != falling || (interpolates && unfollowed > 1U);
            return encode_frame(next, frame, commands, device, restarts).transform([&](NSArray* resources) {
                next.falling = falling;
                std::ranges::for_each(promotion, [&](Made& effect) { cache.place(std::move(effect), placed); });
                unfollowed = interpolates ? 0U : std::saturating_add(unfollowed, restarts ? 2U : 1U);
                return resources;
            });
        };
        const auto found = cache.find(key, scaler);
        const auto start = [&](const Building& with) { return make_effect(key, with).and_then([&](Made fresh) { return record(fresh, std::nullopt); }); };
        return found ? record(cache.effects[*found], found) : building(key, scaler, false).and_then(start);
    }
};

auto reconstruction_scaler_create(METAL_OBJECT(MTLDevice) device, reconstruction_scaler* _Nullable* _Nonnull scaler, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        *scaler = nullptr;
        return required(static_cast<id<MTLDevice>>(device), nil, "a scaler needs a Metal device", Cause::missing).transform([&](id<MTLDevice> gpu) {
            *scaler = std::make_unique<reconstruction_scaler>(gpu, supports_of(gpu)).release();
        });
    });
}

auto reconstruction_scaler_prepare(reconstruction_scaler* scaler, const reconstruction_frame* frame, reconstruction_commands commands, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return key_of(*frame, commands, scaler->device, scaler->supports).and_then([&](const Key& key) { return scaler->prepare(key); }); });
}

auto reconstruction_scaler_encode(
    reconstruction_scaler* scaler, const reconstruction_frame* frame, METAL_OBJECT(NSObject) commands, void* _Nullable* _Nullable resources, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        std::ranges::for_each(filled(resources), [](void* _Nullable* into) static { *into = nullptr; });
        return Command_buffer::open(commands, scaler->device, frame->fence, resources != nullptr)
            .and_then([&](const Command_buffer& buffer) {
                return key_of(*frame, buffer.kind(), scaler->device, scaler->supports).and_then([&](const Key& key) {
                    return check_values(*frame, key.effect).and_then([&] { return scaler->encode(*frame, key, buffer); });
                });
            })
            .transform([&](NSArray* held) { std::ranges::for_each(filled(resources), [&](void* _Nullable* into) { *into = (__bridge_retained void*)held; }); });
    });
}

auto reconstruction_scaler_destroy(reconstruction_scaler* _Nullable scaler) noexcept -> void { const std::unique_ptr<reconstruction_scaler> ended{scaler}; }

#pragma clang assume_nonnull end
