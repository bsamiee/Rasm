#include "frames.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cfloat>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <initializer_list>
#include <limits>
#include <memory>
#include <mutex>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;
using graphics::scheduling::Cause;
using graphics::scheduling::Detail;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::reported;
using graphics::scheduling::required;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Effect : std::uint8_t { spatial, temporal, denoised, interpolated };

enum class Resolution : std::uint8_t { render, motion, output, texel };

constexpr auto effect_count = 4UZ;
constexpr auto most_inputs = 12UZ;

struct Extent {
    NSUInteger width;
    NSUInteger height;

    static auto of(id<MTLTexture> _Nullable image) -> Extent { return {.width = image.width, .height = image.height}; }

    static auto of(metal_grid_origin size) -> Extent { return {.width = size.x, .height = size.y}; }

    auto within(Extent bounds, metal_grid_origin origin) const -> bool {
        return width <= bounds.width && height <= bounds.height && origin.x <= bounds.width - width && origin.y <= bounds.height - height;
    }

    auto operator==(const Extent&) const noexcept -> bool = default;
};

struct Limits {
    float least{1.0F};
    float most{std::numeric_limits<float>::infinity()};
};

struct Check {
    bool holds;
    std::string_view field;
    std::string_view reason;
    Cause cause{Cause::invalid};
};

struct Key {
    Effect effect;
    reconstruction_commands commands;
    Extent rendered;
    Extent shown;
    std::array<MTLPixelFormat, most_inputs> formats{};
    MTLPixelFormat output;
    reconstruction_color_mode mode{};
    bool jittered_motion{};
    bool enlarged_motion{};
    bool resizes{};

    auto operator==(const Key&) const noexcept -> bool = default;
};

struct Made {
    Key key;
    id effect;
    id _Nullable scaler{};
    std::array<id<MTLTexture> _Nullable, most_inputs + 1UZ> copies{};
    id<MTLResidencySet> _Nullable resident{};
    bool started{};

    auto serves(const Key& wanted, id _Nullable joined) const -> bool { return key == wanted && scaler == joined; }
};

struct Slot {
    std::optional<Made> current{};
    std::optional<Made> prepared{};

    auto find(const Key& key, id _Nullable joined) const -> std::optional<Made> {
        const auto matching = [&](const Made& made) { return made.serves(key, joined) ? std::optional{made} : std::nullopt; };
        return current.and_then(matching).or_else([&] { return prepared.and_then(matching); });
    }
};

struct Building {
    id<MTLDevice> device;
    id<MTL4Compiler> _Nullable compiler;
    id<MTLFXFrameInterpolatableScaler> _Nullable scaler;
    bool waits;
};

struct Copy {
    id<MTLTexture> from;
    id<MTLTexture> into;
};

struct Binding {
    id<MTLTexture> _Nullable used;
    std::optional<Copy> copy{};
};

template <typename Descriptor, typename Scaler>
struct Input {
    std::string_view field;
    bool needed;
    Resolution resolution;
    id<MTLTexture> _Nullable (*read)(const reconstruction_frame&);
    void (*describe)(Descriptor*, MTLPixelFormat);
    MTLTextureUsage (*usage)(Scaler);
    void (*bind)(Scaler, id<MTLTexture> _Nullable);
};

template <typename Descriptor, typename Scaler, std::size_t Count>
struct Form {
    std::string_view asked;
    std::array<Input<Descriptor, Scaler>, Count> inputs;
    Limits (*limits)(id<MTLDevice>);
    void (*describe)(Descriptor*, const Key&, const Building&);
    id _Nullable (*make)(Descriptor*, const Building&);
    void (*configure)(Scaler, const reconstruction_frame&, const Key&, bool);
    void (*encode)(id, id<NSObject>, reconstruction_commands);
};

// --- [CAMERA]

auto matrix(const metal_packed_float4x4& packed) -> simd_float4x4 {
    const auto rows = std::bit_cast<std::array<simd_float4, 4>>(packed);
    return simd_matrix_from_rows(rows[0], rows[1], rows[2], rows[3]);
}

struct Lens {
    float nearest;
    float farthest;
    float field_of_view;
    float aspect;

    static auto of(const reconstruction_frame& frame) -> Lens {
        const auto clip = matrix(frame.view_to_clip);
        const auto divisor = clip.columns[2].w;
        const auto distance = [&](float depth) {
            const auto along = std::abs((depth * clip.columns[3].w - clip.columns[3].z) / (clip.columns[2].z - depth * divisor));
            return std::isfinite(along) ? along : FLT_MAX;
        };
        const auto front = frame.depth_reversed != 0U ? 1.0F : 0.0F;
        constexpr auto degrees = 180.0F / std::numbers::pi_v<float>;
        return {
            .nearest = distance(front),
            .farthest = distance(1.0F - front),
            .field_of_view = divisor != 0.0F ? 2.0F * degrees * std::atan(std::abs(divisor / clip.columns[1].y)) : 0.0F,
            .aspect = std::abs(clip.columns[1].y / clip.columns[0].x)
        };
    }
};

// --- [EFFECTS]

constexpr auto factor_of(float stated) -> float { return stated != 0.0F ? stated : 1.0F; }

auto filled_extent(const reconstruction_frame& frame, Extent whole) -> Extent { return frame.content_size.x != 0U ? Extent::of(frame.content_size) : whole; }

constexpr auto place_frame = [](auto scaler, const reconstruction_frame& frame) static {
    scaler.jitterOffsetX = frame.jitter.x;
    scaler.jitterOffsetY = frame.jitter.y;
    scaler.motionVectorScaleX = factor_of(frame.motion_scale.x);
    scaler.motionVectorScaleY = factor_of(frame.motion_scale.y);
    scaler.depthReversed = frame.depth_reversed != 0U;
};

auto unlimited(id<MTLDevice>) -> Limits { return {}; }

template <typename Descriptor>
auto limits_of(id<MTLDevice> device) -> Limits {
    return {.least = [Descriptor supportedInputContentMinScaleForDevice:device], .most = [Descriptor supportedInputContentMaxScaleForDevice:device]};
}

template <typename Classic, typename Modern>
auto encode_effect(id effect, id<NSObject> commands, reconstruction_commands kind) -> void {
    kind == reconstruction_commands_metal4 ? [static_cast<Modern>(effect) encodeToCommandBuffer:static_cast<id<MTL4CommandBuffer>>(commands)]
                                           : [static_cast<Classic>(effect) encodeToCommandBuffer:static_cast<id<MTLCommandBuffer>>(commands)];
}

#define INPUT(size, need, path, property, wanted, ...) \
    {.field = #path, \
        .needed = need, \
        .resolution = Resolution::size, \
        .read = [](const reconstruction_frame& frame) static { return static_cast<id<MTLTexture>>(frame.path); }, \
        .describe = [](auto descriptor, MTLPixelFormat format) static { __VA_ARGS__; }, \
        .usage = []([[maybe_unused]] auto scaler) static -> MTLTextureUsage { return wanted; }, \
        .bind = [](auto scaler, id<MTLTexture> _Nullable image) static { scaler.property = image; }}

#define NEEDED(size, member, path) INPUT(size, true, path, member##Texture, scaler.member##TextureUsage, descriptor.member##TextureFormat = format)

#define OPTIONAL(size, member, path) \
    INPUT(size, false, path, member##Texture, scaler.member##TextureUsage, descriptor.member##TextureFormat = format; descriptor.member##TextureEnabled = format != MTLPixelFormatInvalid)

#define EXPOSURE INPUT(texel, false, exposure, exposureTexture, MTLTextureUsageShaderRead, descriptor.autoExposureEnabled = format == MTLPixelFormatInvalid)

constexpr Form<MTLFXSpatialScalerDescriptor, id<MTLFXSpatialScalerBase>, 1UZ> spatial_form{
    .asked = "color",
    .inputs = {{NEEDED(render, color, color)}},
    .limits = unlimited,
    .describe =
        [](MTLFXSpatialScalerDescriptor* descriptor, const Key& key, const Building&) static {
            constexpr std::array modes{MTLFXSpatialScalerColorProcessingModePerceptual, MTLFXSpatialScalerColorProcessingModeLinear, MTLFXSpatialScalerColorProcessingModeHDR};
            descriptor.colorProcessingMode = modes[std::to_underlying(key.mode)];
        },
    .make =
        [](MTLFXSpatialScalerDescriptor* descriptor, const Building& with) static {
            const id<MTL4Compiler> compiler = with.compiler;
            return compiler != nil ? static_cast<id>([descriptor newSpatialScalerWithDevice:with.device compiler:compiler]) : static_cast<id>([descriptor newSpatialScalerWithDevice:with.device]);
        },
    .configure =
        [](id<MTLFXSpatialScalerBase> scaler, const reconstruction_frame& frame, const Key& key, bool) static {
            const auto content = filled_extent(frame, key.rendered);
            scaler.inputContentWidth = content.width;
            scaler.inputContentHeight = content.height;
        },
    .encode = encode_effect<id<MTLFXSpatialScaler>, id<MTL4FXSpatialScaler>>
};

constexpr Form<MTLFXTemporalScalerDescriptor, id<MTLFXTemporalScalerBase>, 5UZ> temporal_form{
    .asked = "motion",
    .inputs = {{NEEDED(render, color, color), NEEDED(render, depth, depth), NEEDED(motion, motion, motion), OPTIONAL(render, reactiveMask, reactive), EXPOSURE}},
    .limits = limits_of<MTLFXTemporalScalerDescriptor>,
    .describe =
        [](MTLFXTemporalScalerDescriptor* descriptor, const Key& key, const Building& with) static {
            const auto [least, most] = key.resizes ? limits_of<MTLFXTemporalScalerDescriptor>(with.device) : Limits{.least = descriptor.inputContentMinScale, .most = descriptor.inputContentMaxScale};
            descriptor.requiresSynchronousInitialization = with.waits;
            descriptor.jitteredMotionVectorsEnabled = key.jittered_motion;
            descriptor.outputResolutionMotionVectorsEnabled = key.enlarged_motion;
            descriptor.inputContentPropertiesEnabled = key.resizes;
            descriptor.inputContentMinScale = least;
            descriptor.inputContentMaxScale = most;
        },
    .make =
        [](MTLFXTemporalScalerDescriptor* descriptor, const Building& with) static {
            const id<MTL4Compiler> compiler = with.compiler;
            return compiler != nil ? static_cast<id>([descriptor newTemporalScalerWithDevice:with.device compiler:compiler]) : static_cast<id>([descriptor newTemporalScalerWithDevice:with.device]);
        },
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
            scaler.preExposure = factor_of(frame.pre_exposure);
        },
    .encode = encode_effect<id<MTLFXTemporalScaler>, id<MTL4FXTemporalScaler>>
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
            OPTIONAL(render, specularHitDistance, guides->hit_distance),
            OPTIONAL(render, denoiseStrengthMask, guides->strength),
            OPTIONAL(render, transparencyOverlay, guides->overlay),
            OPTIONAL(render, reactiveMask, reactive),
            EXPOSURE}},
    .limits = limits_of<MTLFXTemporalDenoisedScalerDescriptor>,
    .describe = [](MTLFXTemporalDenoisedScalerDescriptor* descriptor, const Key&, const Building& with) static { descriptor.requiresSynchronousInitialization = with.waits; },
    .make =
        [](MTLFXTemporalDenoisedScalerDescriptor* descriptor, const Building& with) static {
            const id<MTL4Compiler> compiler = with.compiler;
            return compiler != nil ? static_cast<id>([descriptor newTemporalDenoisedScalerWithDevice:with.device compiler:compiler])
                                   : static_cast<id>([descriptor newTemporalDenoisedScalerWithDevice:with.device]);
        },
    .configure =
        [](id<MTLFXTemporalDenoisedScalerBase> scaler, const reconstruction_frame& frame, const Key&, bool restarts) static {
            place_frame(scaler, frame);
            scaler.shouldResetHistory = restarts;
            scaler.worldToViewMatrix = matrix(frame.world_to_view);
            scaler.viewToClipMatrix = matrix(frame.view_to_clip);
            scaler.preExposure = factor_of(frame.pre_exposure);
        },
    .encode = encode_effect<id<MTLFXTemporalDenoisedScaler>, id<MTL4FXTemporalDenoisedScaler>>
};

constexpr Form<MTLFXFrameInterpolatorDescriptor, id<MTLFXFrameInterpolatorBase>, 6UZ> interpolated_form{
    .asked = "interval",
    .inputs =
        {{NEEDED(output, color, color),
            NEEDED(render, depth, depth),
            NEEDED(render, motion, motion),
            INPUT(output, false, interval->overlay, uiTexture, scaler.uiTextureUsage, descriptor.uiTextureFormat = format),
            INPUT(output, false, interval->previous, prevColorTexture, scaler.colorTextureUsage, descriptor.requiresPrevColorTexture = format != MTLPixelFormatInvalid),
            INPUT(output, false, interval->distortion, distortionTexture, MTLTextureUsageShaderRead, descriptor.distortionTextureEnabled = format != MTLPixelFormatInvalid)}},
    .limits = unlimited,
    .describe = [](MTLFXFrameInterpolatorDescriptor* descriptor, const Key&, const Building& with) static { descriptor.scaler = with.scaler; },
    .make =
        [](MTLFXFrameInterpolatorDescriptor* descriptor, const Building& with) static {
            const id<MTL4Compiler> compiler = with.compiler;
            return compiler != nil ? static_cast<id>([descriptor newFrameInterpolatorWithDevice:with.device compiler:compiler])
                                   : static_cast<id>([descriptor newFrameInterpolatorWithDevice:with.device]);
        },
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
    .encode = encode_effect<id<MTLFXFrameInterpolator>, id<MTL4FXFrameInterpolator>>
};

#undef EXPOSURE
#undef OPTIONAL
#undef NEEDED
#undef INPUT

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    __builtin_verbose_trap("reconstruction", "a frame names no MetalFX effect");
}

auto effect_of(const reconstruction_frame& frame) -> Effect {
    return frame.interval != nullptr ? Effect::interpolated : frame.guides != nullptr ? Effect::denoised : frame.motion != nil ? Effect::temporal : Effect::spatial;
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

auto enlarges(const reconstruction_effect_support& support, Extent from, Extent into) -> bool {
    const auto within = [&](NSUInteger shorter, NSUInteger longer) {
        const auto growth = static_cast<float>(longer) / static_cast<float>(shorter);
        return growth >= support.least_enlargement && growth <= support.most_enlargement;
    };
    return within(from.width, into.width) && within(from.height, into.height);
}

// --- [FRAME_DECODING]

auto accepted(std::initializer_list<Check> checks) -> std::expected<void, Failure> {
    const auto* const broken = std::ranges::find(checks, false, &Check::holds);
    const auto refused = [](const Check& check) static {
        const std::string field{check.field};
        return std::unexpected{
            Failure{.cause = check.cause, .message = std::format("{} {}", field, check.reason), .place = field, .details = {Detail{.key = SCHEDULING_ERROR_CONTROL_KEY, .value = field}}}
        };
    };
    return broken != checks.end() ? refused(*broken) : std::expected<void, Failure>{};
}

auto check_texture(id<MTLTexture> _Nullable image, id<MTLDevice> device, std::string_view field, bool needed) -> std::expected<void, Failure> {
    return accepted(
        {{.holds = image != nil || !needed, .field = field, .reason = "is missing from the frame", .cause = Cause::missing},
            {.holds = image == nil || image.device == device, .field = field, .reason = "belongs to another device than the scaler"},
            {.holds = image == nil || (image.textureType == MTLTextureType2D && image.storageMode != MTLStorageModeMemoryless),
                .field = field,
                .reason = "must be a two-dimensional texture that stays in memory"}});
}

auto key_of(const reconstruction_frame& frame, reconstruction_commands commands, id<MTLDevice> device, const reconstruction_effect_support& support) -> std::expected<Key, Failure> {
    const auto effect = effect_of(frame);
    const id<MTLTexture> output = frame.output;
    const id<MTLTexture> exposure = frame.exposure;
    const auto shown = Extent::of(output);
    const auto rendered = Extent::of(effect == Effect::interpolated ? frame.depth : frame.color);
    const auto moved = Extent::of(frame.motion);
    const auto content = filled_extent(frame, rendered);
    const bool enlarged_motion = effect == Effect::temporal && moved != rendered && moved == shown;
    const std::array sizes{rendered, enlarged_motion ? shown : rendered, shown, Extent{.width = 1U, .height = 1U}};
    return with_form(effect, [&](const auto& form) {
        const auto runs = [&] {
            const auto usable = commands == reconstruction_commands_metal4 ? support.metal4 : support.metal3;
            return accepted({{.holds = usable != 0U, .field = form.asked, .reason = "cannot be served, as the device lacks its MetalFX effect for these commands", .cause = Cause::unsupported}});
        };
        const auto fits = [&] {
            return each(form.inputs, [&](const auto& input) {
                const id<MTLTexture> image = input.read(frame);
                return check_texture(image, device, input.field, input.needed).and_then([&] {
                    return accepted(
                        {{.holds = image == nil || Extent::of(image) == sizes[std::to_underlying(input.resolution)],
                            .field = input.field,
                            .reason = "differs in size from the pictures it goes with"}});
                });
            });
        };
        const auto arranged = [&] {
            return accepted(
                {{.holds = !output.framebufferOnly, .field = "output", .reason = "can only be drawn to, as its layer has framebufferOnly on"},
                    {.holds = (frame.content_size.x == 0U) == (frame.content_size.y == 0U) && content.within(rendered, frame.content_origin),
                        .field = "content_size",
                        .reason = "reaches past the textures it lies in"},
                    {.holds = effect != Effect::denoised || content == rendered, .field = "content_size", .reason = "must cover its textures where noise guides are given"},
                    {.holds = effect != Effect::spatial || (frame.content_origin.x == 0U && frame.content_origin.y == 0U),
                        .field = "content_origin",
                        .reason = "must be 0 for a picture without motion"},
                    {.holds = enlarges(support, content, shown), .field = "output", .reason = "enlarges the picture past the limits of the device, within which reconstruction_render_size stays"},
                    {.holds = exposure == nil || exposure.pixelFormat == MTLPixelFormatR16Float, .field = "exposure", .reason = "must hold its texel as R16Float"},
                    {.holds = frame.color_mode <= reconstruction_color_mode_hdr, .field = "color_mode", .reason = "names no encoding"},
                    {.holds = frame.motion_jittered == 0U || effect == Effect::temporal,
                        .field = "motion_jittered",
                        .reason = "must be 0 beside noise guides or an interval, where MetalFX takes motion free of jitter"}});
        };
        return runs().and_then([&] { return check_texture(output, device, "output", true); }).and_then(fits).and_then(arranged).transform([&] {
            Key key{
                .effect = effect,
                .commands = commands,
                .rendered = rendered,
                .shown = shown,
                .output = output.pixelFormat,
                .mode = effect == Effect::spatial ? frame.color_mode : reconstruction_color_mode_perceptual,
                .jittered_motion = frame.motion_jittered != 0U,
                .enlarged_motion = enlarged_motion,
                .resizes = effect == Effect::temporal && frame.content_size.x != 0U
            };
            std::ranges::transform(form.inputs, key.formats.begin(), [&](const auto& input) {
                const id<MTLTexture> image = input.read(frame);
                return image != nil ? image.pixelFormat : MTLPixelFormatInvalid;
            });
            return key;
        });
    });
}

auto check_values(const reconstruction_frame& frame, Effect effect) -> std::expected<void, Failure> {
    const bool moving = effect != Effect::spatial;
    const bool projected = effect == Effect::denoised || effect == Effect::interpolated;
    const auto finite = [](packed_float2 pair) static { return std::isfinite(pair.x) && std::isfinite(pair.y); };
    const auto inverts = [](const metal_packed_float4x4& transform) static {
        const auto volume = simd_determinant(matrix(transform));
        return std::isfinite(volume) && volume != 0.0F;
    };
    const auto lasts = [](float seconds) static { return seconds > 0.0F && std::isfinite(seconds); };
    return accepted(
        {{.holds = !moving || finite(frame.jitter), .field = "jitter", .reason = "must be finite"},
            {.holds = !moving || finite(frame.motion_scale), .field = "motion_scale", .reason = "must be finite"},
            {.holds = !moving || (frame.pre_exposure >= 0.0F && std::isfinite(frame.pre_exposure)), .field = "pre_exposure", .reason = "must be positive, or 0 for none"},
            {.holds = !projected || inverts(frame.world_to_view), .field = "world_to_view", .reason = "must have an inverse"},
            {.holds = !projected || inverts(frame.view_to_clip), .field = "view_to_clip", .reason = "must have an inverse"},
            {.holds = effect != Effect::interpolated || lasts(frame.interval->seconds), .field = "interval->seconds", .reason = "must be positive"}});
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
            return Made{.key = key, .effect = effect, .scaler = with.scaler};
        });
    });
}

// --- [ENCODING]

auto grants(id<MTLTexture> image, MTLTextureUsage usage) -> bool { return image.usage == MTLTextureUsageUnknown || (image.usage & usage) == usage; }

auto encode_copies(std::span<const Copy> copies, id<NSObject> commands, reconstruction_commands kind, id<MTLFence> _Nullable fence) -> void {
    const auto order = filled(fence);
    const auto pending = copies.empty() ? std::nullopt : std::optional{copies};
    const auto copy = [&](auto encoder) { std::ranges::for_each(copies, [&](const Copy& pair) { [encoder copyFromTexture:pair.from toTexture:pair.into]; }); };
    const auto classic = [&] {
        const id<MTLBlitCommandEncoder> encoder = [static_cast<id<MTLCommandBuffer>>(commands) blitCommandEncoder];
        std::ranges::for_each(order, [&](id<MTLFence> held) { [encoder waitForFence:held]; });
        copy(encoder);
        std::ranges::for_each(order, [&](id<MTLFence> held) { [encoder updateFence:held]; });
        [encoder endEncoding];
    };
    const auto modern = [&] {
        const id<MTL4ComputeCommandEncoder> encoder = [static_cast<id<MTL4CommandBuffer>>(commands) computeCommandEncoder];
        [encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        std::ranges::for_each(order, [&](id<MTLFence> held) { [encoder waitForFence:held beforeEncoderStages:MTLStageBlit]; });
        copy(encoder);
        std::ranges::for_each(order, [&](id<MTLFence> held) { [encoder updateFence:held afterEncoderStages:MTLStageBlit]; });
        [encoder barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [encoder endEncoding];
    };
    std::ranges::for_each(pending, [&](std::span<const Copy>) { kind == reconstruction_commands_metal4 ? modern() : classic(); });
}

auto encode_frame(Made& made, const reconstruction_frame& frame, id<NSObject> commands, id<MTLDevice> device, bool restarts) -> std::expected<NSArray*, Failure> {
    return with_form(made.key.effect, [&]<typename Descriptor, typename Scaler, std::size_t Count>(const Form<Descriptor, Scaler, Count>& form) -> std::expected<NSArray*, Failure> {
        const Scaler scaler = made.effect;
        const id<MTLTexture> output = frame.output;
        const auto kind = made.key.commands;
        const auto copy_for = [&](std::size_t place, id<MTLTexture> image, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, Failure> {
            const id<MTLTexture> kept = made.copies[place];
            const auto keep = [&](id<MTLTexture> fresh) {
                NSError* error = nil;
                const id<MTLResidencySet> known = made.resident;
                const id<MTLResidencySet> opened = known != nil ? known : [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
                return required(opened, error, "the copies of a frame could not be made resident").transform([&](id<MTLResidencySet> set) {
                    [set addAllocation:fresh];
                    [set commit];
                    made.resident = set;
                    made.copies[place] = fresh;
                    return fresh;
                });
            };
            return kept != nil ? std::expected<id<MTLTexture>, Failure>{kept}
                               : graphics::scheduling::texture(device, {.format = image.pixelFormat, .extent = MTLSizeMake(image.width, image.height, 1U), .usage = usage}).and_then(keep);
        };
        const auto bound = [&](const auto& entry) -> std::expected<Binding, Failure> {
            const auto& [index, input] = entry;
            const id<MTLTexture> image = input.read(frame);
            const auto usage = input.usage(scaler);
            const auto copied = [&](id<MTLTexture> into) { return Binding{.used = into, .copy = Copy{.from = image, .into = into}}; };
            return image == nil || grants(image, usage) ? std::expected<Binding, Failure>{Binding{.used = image}} : copy_for(static_cast<std::size_t>(index), image, usage).transform(copied);
        };
        const auto targeted = [&](const std::vector<Binding>& inputs) -> std::expected<Binding, Failure> {
            const MTLTextureUsage usage = scaler.outputTextureUsage;
            const bool shared = std::ranges::any_of(inputs, [&](const Binding& input) { return graphics::scheduling::aliases(input.used, output); });
            const auto copied = [&](id<MTLTexture> written) { return Binding{.used = written, .copy = Copy{.from = written, .into = output}}; };
            return output.storageMode == MTLStorageModePrivate && grants(output, usage) && !shared ? std::expected<Binding, Failure>{Binding{.used = output}}
                                                                                                   : copy_for(most_inputs, output, usage).transform(copied);
        };
        const auto record = [&](const std::vector<Binding>& inputs, const Binding& target) -> NSArray* {
            const auto copies = inputs | std::views::transform(&Binding::copy) | std::views::join | std::ranges::to<std::vector>();
            NSMutableArray* const held = [NSMutableArray arrayWithObject:made.effect];
            const auto keep = [&](id _Nullable object) { std::ranges::for_each(filled(object), [&](id resource) { [held addObject:resource]; }); };
            std::ranges::for_each(std::array<id, 5>{made.scaler, made.resident, frame.fence, output, target.used}, keep);
            std::ranges::for_each(inputs, keep, &Binding::used);
            std::ranges::for_each(copies, keep, &Copy::from);
            std::ranges::for_each(filled(made.resident), [&](id<MTLResidencySet> set) {
                kind == reconstruction_commands_metal4 ? [static_cast<id<MTL4CommandBuffer>>(commands) useResidencySet:set] : [static_cast<id<MTLCommandBuffer>>(commands) useResidencySet:set];
            });
            encode_copies(copies, commands, kind, frame.fence);
            std::ranges::for_each(std::views::zip(form.inputs, inputs), [&](const auto& entry) {
                const auto& [input, binding] = entry;
                input.bind(scaler, binding.used);
            });
            form.configure(scaler, frame, made.key, restarts || !made.started);
            scaler.outputTexture = target.used;
            scaler.fence = frame.fence;
            form.encode(scaler, commands, kind);
            std::ranges::for_each(target.copy, [&](const Copy& delivered) { encode_copies(std::span{&delivered, 1UZ}, commands, kind, frame.fence); });
            std::ranges::for_each(form.inputs, [&](const auto& input) { input.bind(scaler, nil); });
            scaler.outputTexture = nil;
            scaler.fence = nil;
            return held;
        };
        return traverse(std::views::enumerate(form.inputs), bound).and_then([&](const std::vector<Binding>& inputs) {
            return targeted(inputs).transform([&](const Binding& target) { return record(inputs, target); });
        });
    });
}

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

    auto key(const reconstruction_frame& frame, reconstruction_commands commands) const -> std::expected<Key, Failure> {
        return key_of(frame, commands, device, supports[std::to_underlying(effect_of(frame))]);
    }

    auto slot(const Key& key) -> Slot& { return key.effect == Effect::interpolated ? interpolating : enlarging; }

    auto joined(const Key& key, bool ahead) const -> id<MTLFXFrameInterpolatableScaler> _Nullable {
        const auto shares = [&](const Made& made) {
            const bool same = made.key.effect != Effect::spatial && made.key.commands == key.commands && made.key.rendered == key.rendered && made.key.shown == key.shown;
            return same ? std::optional{static_cast<id<MTLFXFrameInterpolatableScaler>>(made.effect)} : std::nullopt;
        };
        const auto next = ahead ? enlarging.prepared.and_then(shares) : std::nullopt;
        return key.effect == Effect::interpolated ? next.or_else([&] { return enlarging.current.and_then(shares); }).value_or(nil) : nil;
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
            const std::unique_lock held{turn};
            const auto scaler = joined(key, true);
            return slot(key).find(key, scaler) ? std::expected<std::optional<Building>, Failure>{}
                                               : building(key, scaler, true).transform([](const Building& with) static { return std::optional{with}; });
        };
        const auto keep = [&](const Made& made) {
            const std::unique_lock held{turn};
            auto& mine = slot(key);
            mine.prepared = mine.find(key, made.scaler) ? std::move(mine.prepared) : std::optional{made};
        };
        return started().and_then([&](const std::optional<Building>& with) { return with ? make_effect(key, *with).transform(keep) : std::expected<void, Failure>{}; });
    }

    auto encode(const reconstruction_frame& frame, const Key& key, id<NSObject> commands) -> std::expected<NSArray*, Failure> {
        const std::unique_lock held{turn};
        const bool interpolates = key.effect == Effect::interpolated;
        const auto scaler = joined(key, false);
        auto& mine = slot(key);
        const auto found = mine.find(key, scaler);
        const auto made = found ? std::expected<Made, Failure>{*found} : building(key, scaler, false).and_then([&](const Building& with) { return make_effect(key, with); });
        const bool restarts = frame.reset != 0U || (interpolates && unfollowed > 1U);
        return made.and_then([&](Made next) {
            return encode_frame(next, frame, commands, device, restarts).transform([&](NSArray* resources) {
                next.started = true;
                mine.prepared = mine.prepared.and_then([&](const Made& waiting) { return waiting.serves(key, scaler) ? std::nullopt : std::optional{waiting}; });
                mine.current = std::move(next);
                unfollowed = interpolates ? 0U : std::saturating_add(unfollowed, 1U);
                return resources;
            });
        });
    }
};

// --- [SUPPORT_API]

auto reconstruction_support_read(METAL_OBJECT(MTLDevice) device) noexcept -> reconstruction_support {
    return {
        .enlargement = support_of(Effect::spatial, device),
        .temporal_enlargement = support_of(Effect::temporal, device),
        .denoised_enlargement = support_of(Effect::denoised, device),
        .interpolation = support_of(Effect::interpolated, device),
        .light_filter = {.metal3 = MPSSupportsMTLDevice(device) ? 1U : 0U, .metal4 = 0U, .least_enlargement = 1.0F, .most_enlargement = 1.0F}
    };
}

auto reconstruction_render_size(METAL_OBJECT(MTLDevice) device, metal_grid_origin output, float enlargement) noexcept -> metal_grid_origin {
    const std::array supports{support_of(Effect::temporal, device), support_of(Effect::denoised, device)};
    const auto [least, most] = std::ranges::fold_left(supports, Limits{}, [](Limits held, const reconstruction_effect_support& support) static {
        const bool usable = support.metal3 != 0U || support.metal4 != 0U;
        return usable ? Limits{.least = std::max(held.least, support.least_enlargement), .most = std::min(held.most, support.most_enlargement)} : held;
    });
    const auto growth = static_cast<double>(std::fmin(std::fmax(enlargement, least), most));
    const auto side = [&](std::uint32_t length) { return static_cast<std::uint32_t>(std::ceil(static_cast<double>(length) / growth)); };
    return {.x = side(output.x), .y = side(output.y)};
}

auto reconstruction_jitter(uint32_t frame, metal_grid_origin color, metal_grid_origin output) noexcept -> packed_float2 {
    constexpr auto inverse = [](this const auto& self, std::uint32_t index, std::uint32_t base) -> float {
        return index == 0U ? 0.0F : (static_cast<float>(index % base) + self(index / base, base)) / static_cast<float>(base);
    };
    constexpr auto samples_per_pixel = 8.0F;
    const auto growth = [](std::uint32_t from, std::uint32_t into) static { return static_cast<float>(std::max(into, 1U)) / static_cast<float>(std::max(from, 1U)); };
    const auto phases = static_cast<std::uint32_t>(std::ceil(samples_per_pixel * std::max(growth(color.x, output.x) * growth(color.y, output.y), 1.0F)));
    const auto index = frame % phases + 1U;
    return {inverse(index, 2U) - 0.5F, inverse(index, 3U) - 0.5F};
}

// --- [SCALER_API]

auto reconstruction_scaler_create(METAL_OBJECT(MTLDevice) device, reconstruction_scaler* _Nullable* _Nonnull scaler, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        *scaler = nullptr;
        return required(static_cast<id<MTLDevice>>(device), nil, "a scaler needs a Metal device", Cause::missing).transform([&](id<MTLDevice> gpu) {
            const std::array supports{support_of(Effect::spatial, gpu), support_of(Effect::temporal, gpu), support_of(Effect::denoised, gpu), support_of(Effect::interpolated, gpu)};
            *scaler = std::make_unique<reconstruction_scaler>(gpu, supports).release();
        });
    });
}

auto reconstruction_scaler_prepare(reconstruction_scaler* scaler, const reconstruction_frame* frame, reconstruction_commands commands, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return scaler->key(*frame, commands).and_then([&](const Key& key) { return scaler->prepare(key); }); });
}

auto reconstruction_scaler_encode(
    reconstruction_scaler* scaler, const reconstruction_frame* frame, METAL_OBJECT(NSObject) commands, void* _Nullable* _Nullable resources, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const bool modern = [commands conformsToProtocol:@protocol(MTL4CommandBuffer)];
        const bool classic = [commands conformsToProtocol:@protocol(MTLCommandBuffer)] && static_cast<id<MTLCommandBuffer>>(commands).status <= MTLCommandBufferStatusEnqueued;
        const auto encode = [&](const Key& key) { return check_values(*frame, key.effect).and_then([&] { return scaler->encode(*frame, key, commands); }); };
        const auto deliver = [&](NSArray* held) {
            const auto keeper = resources == nullptr ? std::optional{static_cast<id<MTLCommandBuffer>>(commands)} : std::nullopt;
            std::ranges::for_each(keeper, [&](id<MTLCommandBuffer> buffer) {
                [buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
                    (void)held;
                }];
            });
            std::ranges::for_each(borrowed(resources), [&](void* _Nullable& into) { into = (__bridge_retained void*)held; });
        };
        return accepted({{.holds = modern || classic, .field = "commands", .reason = "must be a command buffer still open for encoding"},
                            {.holds = !modern || resources != nullptr, .field = "resources", .reason = "must be taken, as a Metal 4 command buffer keeps nothing alive", .cause = Cause::missing}})
            .and_then([&] { return scaler->key(*frame, modern ? reconstruction_commands_metal4 : reconstruction_commands_metal3); })
            .and_then(encode)
            .transform(deliver);
    });
}

auto reconstruction_scaler_destroy(reconstruction_scaler* _Nullable scaler) noexcept -> void { const std::unique_ptr<reconstruction_scaler> ended{scaler}; }

#pragma clang assume_nonnull end
