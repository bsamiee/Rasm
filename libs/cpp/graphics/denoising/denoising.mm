#include "denoising.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <string_view>
#include <tuple>
#include <utility>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <OpenImageDenoise/oidn.hpp>
#include <dispatch/dispatch.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/denoising/interface_digest.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/pixel_format.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Detail;
using graphics::scheduling::drained;
using graphics::scheduling::Extent;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::grants;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::stopped;
using graphics::scheduling::valid;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto mebibyte = std::uint64_t{1} << 20U;
constexpr MTLResourceOptions stage_options = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;

constexpr std::array slot_names{"albedo", "normal", "color", "output"};
constexpr std::array guide_kinds{denoising_kind_albedo, denoising_kind_normal};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [IMAGES]

struct Copy {
    id<MTLTexture> from;
    id<MTLTexture> into;

    static auto between(id<MTLTexture> _Nullable source, id<MTLTexture> _Nullable target) -> std::optional<Copy> {
        const id<MTLTexture> from = source;
        const id<MTLTexture> into = target;
        return from != nil && into != nil && from != into ? std::optional{Copy{.from = from, .into = into}} : std::nullopt;
    }

    auto exact() const -> bool { return from.pixelFormat == into.pixelFormat; }
};

struct Image_bytes {
    NSRange gpu;
    NSRange shared;

    auto overlaps(const Image_bytes& other) const -> bool { return NSIntersectionRange(gpu, other.gpu).length != 0U || NSIntersectionRange(shared, other.shared).length != 0U; }
};

struct Plane {
    id<MTLTexture> _Nullable texture{};
    oidn::BufferRef buffer{};
};

struct Layout {
    std::array<Plane, guide_kinds.size() + 1U> sources{};
    std::array<Plane, guide_kinds.size() + 1U> cleaned{};
    std::array<std::optional<Copy>, guide_kinds.size() + 1U> entering{};
    std::array<std::optional<oidn::FilterRef>, guide_kinds.size() + 1U> passes{};
    std::uint64_t staged{};
    bool narrow{};
};

// --- [QUEUE]

struct Run {
    dispatch_group_t parts{dispatch_group_create()};
    std::mutex lock{};
    std::expected<void, Failure> outcome{};
    Layout layout{};
};

}

__attribute__((objc_subclassing_restricted, visibility("hidden")))
@interface DNOWatchedQueue : NSObject
@property (nonatomic, readonly) id<MTLCommandQueue> queue;
@property (nonatomic) std::shared_ptr<Run> run;

- (instancetype)initWithQueue:(id<MTLCommandQueue>)queue;
- (id<MTLCommandBuffer> _Nullable)commandBuffer;
@end

@implementation DNOWatchedQueue

- (instancetype)initWithQueue:(id<MTLCommandQueue>)queue {
    self = [super init];
    _queue = queue;
    return self;
}

- (id<MTLCommandBuffer> _Nullable)watched:(id<MTLCommandBuffer> _Nullable)commands {
    const auto run = self.run;
    const auto tracked = run ? filled(commands) : std::nullopt;
    std::ranges::for_each(tracked, [run](id<MTLCommandBuffer> made) {
        dispatch_group_enter(run->parts);
        __block std::shared_ptr<Run> pending{run.get(), [run](Run*) { dispatch_group_leave(run->parts); }};
        [made addCompletedHandler:^(id<MTLCommandBuffer> done) {
            const auto finished = std::move(pending);
            const std::scoped_lock held{finished->lock};
            finished->outcome = std::move(finished->outcome).and_then([&] {
                return contain([&] { return done.status == MTLCommandBufferStatusError ? failure(done.error, "the GPU could not finish the denoising") : std::expected<void, Failure>{}; });
            });
        }];
    });
    return commands;
}

- (id<MTLCommandBuffer> _Nullable)commandBuffer {
    return [self watched:[self.queue commandBuffer]];
}

- (id<MTLCommandBuffer> _Nullable)commandBufferWithDescriptor:(MTLCommandBufferDescriptor*)descriptor {
    return [self watched:[self.queue commandBufferWithDescriptor:descriptor]];
}

- (id<MTLCommandBuffer> _Nullable)commandBufferWithUnretainedReferences {
    return [self watched:[self.queue commandBufferWithUnretainedReferences]];
}

- (id _Nullable)forwardingTargetForSelector:(SEL)selector {
    return [self.queue respondsToSelector:selector] ? self.queue : [super forwardingTargetForSelector:selector];
}

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.queue respondsToSelector:selector];
}

- (BOOL)conformsToProtocol:(Protocol*)protocol {
    return [super conformsToProtocol:protocol] || [self.queue conformsToProtocol:protocol];
}

@end

namespace {

// --- [NETWORKS]

struct Setup {
    denoising_kind kind;
    oidn::Quality quality;
    denoising_encoding encoding;
    bool clean;
    std::optional<int> memory;
    Extent extent;
    std::array<MTLPixelFormat, slot_names.size()> formats;

    auto operator==(const Setup&) const -> bool = default;
};

struct Network {
    Setup setup;
    oidn::FilterRef filter;
};

struct Progress {
    std::reference_wrapper<oidn::FilterRef> filter;
    const std::uint32_t* _Nullable cancelled;
    double* _Nullable share;
    double done;
    double span;

    ~Progress() { filter.get().setProgressMonitorFunction(nullptr); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IMAGES]

constexpr auto plain(MTLPixelFormat format) -> bool { return format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatRGBA32Float; }

auto tracked(id<MTLResource> resource) -> bool {
    return resource.hazardTrackingMode == MTLHazardTrackingModeTracked
           || (resource.hazardTrackingMode == MTLHazardTrackingModeDefault && (resource.heap == nil || resource.heap.hazardTrackingMode == MTLHazardTrackingModeTracked));
}

auto lent(id<MTLTexture> _Nullable texture) -> std::optional<Image_bytes> {
    const id<MTLBuffer> buffer = texture.buffer;
    const bool shared = buffer.storageMode == MTLStorageModeShared;
    const bool linear = buffer != nil && texture.parentTexture == nil && plain(texture.pixelFormat) && (shared || buffer.storageMode == MTLStorageModePrivate) && tracked(buffer);
    const auto bytes = [&] {
        const auto block = imaging_pixel_format_layout(texture.pixelFormat, MTLBlitOptionNone).block;
        const auto size = MTLSizeMake(texture.width, texture.height, texture.depth);
        return imaging_pixel_transfer_footprint(block, size, texture.bufferBytesPerRow, {}).required_bytes;
    };
    const auto length = linear && texture.bufferBytesPerRow != 0U ? bytes() : 0UZ;
    const auto range = [&](std::uint64_t base) { return NSMakeRange(base + texture.bufferOffset, length); };
    return length != 0U && length <= std::saturating_sub(buffer.length, texture.bufferOffset)
               ? std::optional{Image_bytes{.gpu = range(buffer.gpuAddress), .shared = shared ? range(std::bit_cast<std::uint64_t>(buffer.contents)) : NSRange{}}}
               : std::nullopt;
}

auto direct_output(id<MTLTexture> image, id<MTLTexture> output) -> std::optional<Image_bytes> {
    const auto destination = lent(output);
    const auto overlaps = [&] {
        const auto source = lent(image);
        return source ? source->overlaps(*destination) : graphics::scheduling::aliases(image, output);
    };
    const bool readable = image.pixelFormat == output.pixelFormat || grants(image, MTLTextureUsageShaderRead);
    return destination && readable && (image == output || !overlaps()) ? destination : std::nullopt;
}

constexpr auto staged_format(MTLPixelFormat format) -> MTLPixelFormat { return plain(format) ? format : MTLPixelFormatRGBA16Float; }

// --- [OPEN_IMAGE_DENOISE]

constexpr auto lightmap(denoising_kind kind) -> bool { return kind == denoising_kind_lightmap || kind == denoising_kind_directional_lightmap; }

auto answered(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto refused = [&message](Cause cause) { return failure(cause, message != nullptr ? message : "Open Image Denoise gave no reason"); };
    switch (device.getError(message)) {
    case oidn::Error::None:
        return {};
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return refused(Cause::invalid);
    case oidn::Error::UnsupportedHardware:
        return refused(Cause::unsupported);
    case oidn::Error::OutOfMemory:
        return refused(Cause::out_of_memory);
    case oidn::Error::Cancelled:
        return failure(Cause::cancelled, "the caller stopped the work");
    case oidn::Error::Unknown:
        return refused(Cause::failed);
    }
    return refused(Cause::failed);
}

auto exceeding(std::uint64_t memory, std::uint64_t staged, std::uint64_t network) -> Failure {
    const auto least = staged + network;
    return {
        .cause = Cause::out_of_memory,
        .message = std::format("memory of {} bytes is less than the {} this picture takes, {} of them for copies that textures over buffers go without", memory, least, staged),
        .place = "memory",
        .details = {
            Detail{.key = SCHEDULING_ERROR_CONTROL_KEY, .value = "memory"},
            Detail{.key = SCHEDULING_ERROR_VALUE_KEY, .value = static_cast<double>(memory)},
            Detail{.key = SCHEDULING_ERROR_LEAST_KEY, .value = static_cast<double>(least)}
        }
    };
}

constexpr auto advanced = [](void* context, double done) static noexcept -> bool {
    const auto& progress = *static_cast<const Progress*>(context);
    std::ranges::for_each(borrowed(progress.share), [&](double& share) { std::atomic_ref<double>{share}.store(progress.done + progress.span * done, std::memory_order_relaxed); });
    return !stopped(borrowed(progress.cancelled));
};

// --- [REQUESTS]

struct Images {
    denoising_request request;
    id<MTLTexture> output;
    std::optional<Image_bytes> destination;
};

constexpr auto quality_of(denoising_quality quality) -> oidn::Quality {
    switch (quality) {
    case denoising_quality_fast:
        return oidn::Quality::Fast;
    case denoising_quality_balanced:
        return oidn::Quality::Balanced;
    case denoising_quality_high:
        return oidn::Quality::High;
    }
    std::unreachable();
}

constexpr auto followed(const denoising_request& request) -> bool { return request.cancelled != nullptr || request.share != nullptr; }

auto accepted(const Images& images, id<MTLDevice> device) -> std::expected<void, Failure> {
    struct Picture {
        id<MTLTexture> _Nullable texture;
        std::string_view name;
        bool written{};
    };

    const auto& [request, output, destination] = images;
    const id<MTLTexture> image = request.image;
    const bool direct = destination.has_value();
    const auto staged = staged_format(image.pixelFormat);
    const bool beauty = request.kind == denoising_kind_beauty;
    const std::array pictures{
        Picture{.texture = image, .name = "image"},
        Picture{.texture = output, .name = "output", .written = true},
        Picture{.texture = request.albedo, .name = slot_names[0]},
        Picture{.texture = request.normal, .name = slot_names[1]}
    };
    const auto usable = [&](const Picture& picture) {
        const auto& [source, name, written] = picture;
        const id<MTLTexture> texture = source;
        const auto format = texture.pixelFormat;
        const auto input = direct ? output.pixelFormat : staged;
        const auto result = direct ? image.pixelFormat : staged;
        const bool converted = format != (written ? result : texture == image ? input : staged_format(format));
        const auto layout = imaging_pixel_format_layout(format, MTLBlitOptionNone);
        const bool packed = layout.component == MTLDataTypeNone && layout.block.width == 1U && layout.block.height == 1U && layout.block.bytes >= sizeof(std::uint32_t);
        const auto supported = [&] {
            return valid(
                {{.holds = layout.sampled == MTLDataTypeFloat && (layout.channels >= 3U || packed), .reason = "has a format without three channels of color", .control = name},
                    {.holds = !converted || grants(texture, written ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead),
                        .reason = written ? "must be writable by shaders to be converted" : "must be readable by shaders to be converted",
                        .control = name},
                    {.holds = tracked(texture), .reason = "must be tracked by Metal, which a heap leaves off unless its descriptor asks for it", .control = name}});
        };
        return texture == nil ? std::expected<void, Failure>{} : Extent::of(image).accepts(texture, device, name).and_then(supported);
    };
    return valid({{.holds = request.kind <= denoising_kind_normal, .reason = "is none this library knows", .control = "kind"},
                     {.holds = request.quality <= denoising_quality_high, .reason = "is none this library knows", .control = "quality"},
                     {.holds = request.encoding <= denoising_encoding_srgb, .reason = "is none this library knows", .control = "encoding"},
                     {.holds = request.guides <= denoising_guides_clean, .reason = "are none this library knows", .control = "guides"},
                     {.holds = beauty || request.albedo == nil, .reason = "guides beauty alone", .control = "albedo"},
                     {.holds = beauty || request.normal == nil, .reason = "guides beauty alone", .control = "normal"},
                     {.holds = request.albedo != nil || request.normal == nil, .cause = Cause::missing, .reason = "is missing beside the normals", .control = "albedo"},
                     {.holds = beauty || request.encoding == denoising_encoding_hdr, .reason = "belongs to beauty alone", .control = "encoding"},
                     {.holds = std::isfinite(request.input_scale) && request.input_scale >= 0.0F, .reason = "must be finite and not negative", .control = "input_scale"},
                     {.holds = beauty || lightmap(request.kind) || request.input_scale == 0.0F, .reason = "must be 0 for albedo and normals", .control = "input_scale"}})
        .and_then([&] { return each(pictures, usable); });
}

}

// --- [FILTERS]

struct denoising_filter {
    denoising_filter(DNOWatchedQueue* queue, oidn::DeviceRef device)
        : queue_{queue},
          device_{std::move(device)},
          conversion_{[[MPSImageConversion alloc] initWithDevice:queue.queue.device
                                                        srcAlpha:MPSAlphaTypeNonPremultiplied
                                                       destAlpha:MPSAlphaTypeNonPremultiplied
                                                 backgroundColor:nullptr
                                                  conversionInfo:nullptr]} {}

    ~denoising_filter() noexcept { device_.sync(); }

    auto release() noexcept -> void {
        dispatch_group_notify_f(
            pending_, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0U), this, [](void* _Nullable held) static { const std::unique_ptr<denoising_filter> owned{static_cast<denoising_filter*>(held)}; });
    }

    auto execute(const Images& images) -> std::expected<void, Failure> {
        const auto& request = images.request;
        return accepted(images, queue_.queue.device).and_then([&] {
            const auto run = std::make_shared<Run>();
            const auto recorded = record(images, run);
            const bool notify = recorded && request.finished != nullptr;
            const auto tell = [&](std::shared_ptr<Run> ended) -> std::expected<void, Failure> {
                const auto finished = request.finished;
                void* const _Nullable context = request.context;
                const auto pending = pending_;
                dispatch_group_enter(pending);
                dispatch_group_notify(ended->parts, reports_, ^{
                    void* _Nullable error = nullptr;
                    const auto status = reported(&error, [&] { return ended->outcome; });
                    finished(context, status, error);
                    dispatch_group_leave(pending);
                });
                return {};
            };
            const auto join = [&] {
                dispatch_group_wait(run->parts, DISPATCH_TIME_FOREVER);
                return notify ? tell(run) : drained(recorded, run->outcome);
            };
            return !notify || followed(request) ? join() : tell(run);
        });
    }

    auto reach(denoising_guides guides) -> std::expected<denoising_reach, Failure> {
        return valid({{.holds = guides <= denoising_guides_clean, .reason = "are none this library knows", .control = "guides"}}).and_then([&] {
            const std::scoped_lock held{lock_};
            settle();
            const auto pixel = device_.newBuffer(3U * sizeof(float));
            auto widest = device_.newFilter("RT");
            widest.set("quality", oidn::Quality::High);
            std::ranges::for_each(std::array{slot_names.front(), slot_names.back()}, [&](const char* name) { widest.setImage(name, pixel, oidn::Format::Float3, 1U, 1U); });
            widest.commit();
            return answered(device_).transform([&] {
                return denoising_reach{
                    .pixels = static_cast<std::uint32_t>(widest.get<int>("tileOverlap")) * (guides == denoising_guides_filtered ? 2U : 1U),
                    .grid = static_cast<std::uint32_t>(widest.get<int>("tileAlignment"))
                };
            });
        });
    }

private:
    DNOWatchedQueue* queue_;
    oidn::DeviceRef device_;
    MPSImageConversion* conversion_;
    dispatch_queue_t reports_{dispatch_queue_create("denoising.reports", DISPATCH_QUEUE_SERIAL)};
    dispatch_group_t pending_{dispatch_group_create()};
    std::mutex lock_{};
    std::array<std::optional<Network>, denoising_kind_normal + 1U> networks_{};
    std::array<Plane, guide_kinds.size() + 1U> stages_{};

    auto record(const Images& images, const std::shared_ptr<Run>& run) -> std::expected<void, Failure> {
        const std::scoped_lock held{lock_};
        const auto when = [this](bool needed) { return needed ? std::optional<denoising_filter&>{*this} : std::nullopt; };
        settle();
        auto outcome = contain([&] {
            return contain([&] {
                return arrange(images, false);
            }).or_else([&](Failure refused) {
                  return refused.cause == Cause::out_of_memory ? arrange(images, true) : std::unexpected{std::move(refused)};
              }).and_then([&](Layout layout) {
                run->layout = std::move(layout);
                queue_.run = run;
                return encode(images, run->layout);
            });
        });
        queue_.run = {};
        std::ranges::for_each(when(!outcome), &denoising_filter::settle);
        std::ranges::for_each(when(!outcome && outcome.error().cause != Cause::cancelled), [](denoising_filter& filter) static { filter.networks_ = {}; });
        return outcome;
    }

    auto settle() -> void {
        device_.sync();
        std::ignore = device_.getError();
    }

    auto arrange(const Images& images, bool narrow) -> std::expected<Layout, Failure> {
        const auto& [request, output, destination] = images;
        const id<MTLTexture> image = request.image;
        const auto extent = Extent::of(image);
        const bool direct = destination.has_value();
        const std::array<id<MTLTexture> _Nullable, guide_kinds.size() + 1U> given{request.albedo, request.normal, image};
        Layout layout{.narrow = narrow};
        const auto borrow = [&](id<MTLTexture> texture) -> std::expected<Plane, Failure> {
            const id<MTLBuffer> metal = texture.buffer;
            const auto* const found = std::ranges::find_if(layout.sources, [&](const Plane& plane) { return plane.texture.buffer == metal; });
            return (found != layout.sources.end() ? std::expected<oidn::BufferRef, Failure>{found->buffer}
                                                  : graphics::scheduling::required(metal, "the texture has no backing buffer").and_then([&](id<MTLBuffer> backing) { return wrap(backing); }))
                .transform([&](oidn::BufferRef buffer) { return Plane{.texture = texture, .buffer = std::move(buffer)}; });
        };
        const auto place = [&](std::size_t at) {
            const id<MTLTexture> texture = given[at];
            const bool guide = at < guide_kinds.size();
            const auto storage = guide ? lent(texture) : std::nullopt;
            const bool readable = guide ? storage && (!direct || !storage->overlaps(*destination)) : direct;
            const bool buffered = texture != nil && (!readable || (guide && request.guides == denoising_guides_filtered));
            const bool half = guide && narrow && (readable || grants(texture, MTLTextureUsageShaderRead));
            return (buffered ? stage(at, extent, half ? MTLPixelFormatRGBA16Float : staged_format(texture.pixelFormat), narrow) : std::expected<Plane, Failure>{}).and_then([&](Plane staged) {
                stages_[at] = staged;
                layout.staged += staged.texture.buffer.length;
                return (readable ? borrow(guide ? texture : output) : std::expected<Plane, Failure>{staged}).transform([&](Plane source) {
                    layout.entering[at] = Copy::between(texture, source.texture);
                    layout.sources[at] = std::move(source);
                    layout.cleaned[at] = buffered ? std::move(staged) : layout.sources[at];
                });
            });
        };
        const auto prepare = [&](std::size_t at) { return committed(request, layout, at).transform([&](oidn::FilterRef filter) { layout.passes[at] = std::move(filter); }); };
        const auto guides = std::views::indices(guide_kinds.size()) | std::views::take_while([&](std::size_t at) { return request.guides == denoising_guides_filtered && given[at] != nil; });
        return each(std::views::indices(given.size()), place).and_then([&] { return prepare(guide_kinds.size()); }).and_then([&] { return each(guides, prepare); }).transform([&] {
            return std::move(layout);
        });
    }

    auto stage(std::size_t at, Extent extent, MTLPixelFormat format, bool tight) -> std::expected<Plane, Failure> {
        auto& held = stages_[at];
        const id<MTLDevice> device = queue_.queue.device;
        const auto size = MTLSizeMake(extent.width, extent.height, 1U);
        const auto block = imaging_pixel_format_layout(format, MTLBlitOptionNone).block;
        const auto alignment = [device minimumLinearTextureAlignmentForPixelFormat:format];
        const auto row = alignment != 0U ? graphics::scheduling::aligned(std::saturating_mul(size.width, block.bytes), alignment) : 0UZ;
        const auto length = row != 0U ? imaging_pixel_transfer_footprint(block, size, row, {.packing = imaging_pixel_plane_packing_pitched}).image_stride : 0UZ;
        const auto existing = held.texture.buffer.length;
        const bool fits = length <= existing && (tight ? length == existing : existing / 2U <= length);
        const auto lay = [&](id<MTLBuffer> backing, oidn::BufferRef shared) {
            MTLTextureDescriptor* const descriptor = graphics::scheduling::describe({.format = format, .extent = size}, backing.resourceOptions);
            return required([backing newTextureWithDescriptor:descriptor offset:0U bytesPerRow:row], "Metal laid no texture over the memory of the denoiser").transform([&](id<MTLTexture> laid) {
                return Plane{.texture = laid, .buffer = std::move(shared)};
            });
        };
        const auto fresh = [&] {
            held = {};
            return graphics::scheduling::buffer({.device = device}, length, stage_options).and_then([&](id<MTLBuffer> made) {
                return wrap(made).and_then([&](oidn::BufferRef shared) { return lay(made, std::move(shared)); });
            });
        };
        return length == 0U                                                                       ? failure(Cause::unsupported, "the picture has no linear Metal storage")
               : fits && Extent::of(held.texture) == extent && held.texture.pixelFormat == format ? std::expected<Plane, Failure>{held}
               : fits                                                                             ? lay(held.texture.buffer, held.buffer)
                                                                                                  : fresh();
    }

    auto wrap(id<MTLBuffer> metal) -> std::expected<oidn::BufferRef, Failure> {
        auto buffer = device_.newBuffer(metal);
        return answered(device_).transform([&] { return std::move(buffer); });
    }

    auto committed(const denoising_request& request, const Layout& layout, std::size_t at) -> std::expected<oidn::FilterRef, Failure> {
        const auto kind = at == guide_kinds.size() ? request.kind : guide_kinds[at];
        const bool beauty = kind == denoising_kind_beauty;
        const bool colored = beauty || lightmap(kind);
        const auto guide = [&](std::size_t slot) -> Plane { return beauty ? layout.cleaned[slot] : kind == guide_kinds[slot] ? layout.sources[at] : Plane{}; };
        const std::array<Plane, slot_names.size()> planes{guide(0U), guide(1U), colored ? layout.sources[at] : Plane{}, layout.cleaned[at]};
        const auto extent = Extent::of(planes.back().texture);
        const bool bounded = request.memory >= mebibyte;
        const auto left = std::saturating_sub(request.memory, layout.staged) / mebibyte;
        const bool full = bounded && left == 0U;
        const Setup setup{
            .kind = kind,
            .quality = quality_of(request.quality),
            .encoding = beauty ? request.encoding : denoising_encoding_hdr,
            .clean = beauty && request.guides != denoising_guides_noisy && planes.front().texture != nil,
            .memory = request.memory != 0U ? std::optional{std::saturating_cast<int>(left)} : std::nullopt,
            .extent = extent,
            .formats = std::apply([](const auto&... plane) static { return std::array{plane.texture.pixelFormat...}; }, planes)
        };
        const auto room = [](bool holds) static { return holds ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "the copies of the textures fill the memory stated"); };
        return room(!full || layout.narrow).and_then([&] { return network(setup); }).and_then([&](oidn::FilterRef filter) {
            std::ranges::for_each(std::views::zip(slot_names, planes), [&](const auto& entry) {
                const auto& [name, plane] = entry;
                std::ranges::for_each(filled(plane.texture), [&](id<MTLTexture> image) {
                    const auto pixels = imaging_pixel_format_layout(image.pixelFormat, MTLBlitOptionNone);
                    const auto channels = pixels.component == MTLDataTypeHalf ? oidn::Format::Half3 : oidn::Format::Float3;
                    filter.setImage(name, plane.buffer, channels, extent.width, extent.height, image.bufferOffset, pixels.block.bytes, image.bufferBytesPerRow);
                });
            });
            filter.set("inputScale", colored && request.input_scale > 0.0F ? request.input_scale : std::numeric_limits<float>::quiet_NaN());
            return room(!full)
                .and_then([&] {
                    filter.commit();
                    return answered(device_);
                })
                .transform_error(
                    [&](const Failure& refused) { return bounded && layout.narrow && refused.cause == Cause::out_of_memory ? exceeding(request.memory, layout.staged, least(filter)) : refused; })
                .transform([&] { return filter; });
        });
    }

    auto network(const Setup& setup) -> std::expected<oidn::FilterRef, Failure> {
        auto& held = networks_[std::to_underlying(setup.kind)];
        const auto make = [&] {
            held.reset();
            auto filter = device_.newFilter(lightmap(setup.kind) ? "RTLightmap" : "RT");
            const auto light = [&](denoising_kind kind) { return setup.kind == kind ? std::optional<oidn::FilterRef&>{filter} : std::nullopt; };
            filter.set("quality", setup.quality);
            std::ranges::for_each(setup.memory, [&](int limit) { filter.set("maxMemoryMB", limit); });
            std::ranges::for_each(light(denoising_kind_directional_lightmap), [](oidn::FilterRef& network) static { network.set("directional", true); });
            std::ranges::for_each(light(denoising_kind_beauty), [&](oidn::FilterRef& network) {
                network.set("hdr", setup.encoding == denoising_encoding_hdr);
                network.set("srgb", setup.encoding == denoising_encoding_srgb);
                network.set("cleanAux", setup.clean);
            });
            return answered(device_).transform([&] { return held.emplace(Network{.setup = setup, .filter = std::move(filter)}).filter; });
        };
        return held && held->setup == setup ? std::expected<oidn::FilterRef, Failure>{held->filter} : make();
    }

    auto least(oidn::FilterRef& filter) -> std::uint64_t {
        const auto exceeds = [&](int mebibytes) {
            filter.set("maxMemoryMB", mebibytes + 1);
            filter.commit();
            return device_.getError() != oidn::Error::None;
        };
        const auto sizes = std::views::indices(std::saturating_cast<int>(queue_.queue.device.recommendedMaxWorkingSetSize / mebibyte));
        return (static_cast<std::uint64_t>(std::ranges::distance(sizes.begin(), std::ranges::partition_point(sizes, exceeds))) + 1U) * mebibyte;
    }

    auto encode(const Images& images, Layout& layout) -> std::expected<void, Failure> {
        const auto& request = images.request;
        const auto ready = layout.passes | std::views::join;
        const auto span = 1.0 / static_cast<double>(std::ranges::distance(ready));
        const auto perform = [&](const auto& entry) {
            const auto& [index, filter] = entry;
            const auto follow = [&] {
                Progress progress{.filter = filter, .cancelled = request.cancelled, .share = request.share, .done = static_cast<double>(index) * span, .span = span};
                filter.setProgressMonitorFunction(advanced, &progress);
                filter.execute();
            };
            followed(request) ? follow() : filter.executeAsync();
            return answered(device_);
        };
        return copy(layout.entering | std::views::join).and_then([&] { return each(std::views::enumerate(ready), perform); }).and_then([&] {
            return copy(Copy::between(layout.cleaned.back().texture, images.output));
        });
    }

    auto copy(std::ranges::forward_range auto&& pairs) -> std::expected<void, Failure> {
        const auto encoded = [&](id<MTLCommandBuffer> commands) {
            const auto run = [&](auto group) -> std::expected<void, Failure> {
                const auto blit = [&] {
                    return required([commands blitCommandEncoder], "Metal gave the denoiser no blit encoder").transform([&](id<MTLBlitCommandEncoder> encoder) {
                        std::ranges::for_each(group, [&](const Copy& pair) { [encoder copyFromTexture:pair.from toTexture:pair.into]; });
                        [encoder endEncoding];
                    });
                };
                const auto convert = [&] -> std::expected<void, Failure> {
                    std::ranges::for_each(group, [&](const Copy& pair) { [conversion_ encodeToCommandBuffer:commands sourceTexture:pair.from destinationTexture:pair.into]; });
                    return {};
                };
                return group.front().exact() ? blit() : convert();
            };
            return each(pairs | std::views::chunk_by([](const Copy& left, const Copy& right) static { return left.exact() == right.exact(); }), run).transform([&] { [commands commit]; });
        };
        @autoreleasepool {
            return std::ranges::empty(pairs) ? std::expected<void, Failure>{} : required([queue_ commandBuffer], "Metal gave the denoiser no command buffer").and_then(encoded);
        }
    }
};

auto denoising_filter_create(METAL_OBJECT(MTLCommandQueue) queue, denoising_filter* _Nullable* _Nonnull filter, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        *filter = nullptr;
        return valid({{.holds = queue != nil, .reason = "a denoiser needs a command queue"}}).and_then([&] {
            DNOWatchedQueue* const watched = [[DNOWatchedQueue alloc] initWithQueue:queue];
            std::ignore = oidn::getError();
            auto device = oidn::newMetalDevice(static_cast<id>(watched));
            return answered(device)
                .and_then([&] {
                    device.commit();
                    return answered(device);
                })
                .transform([&] { *filter = std::make_unique<denoising_filter>(watched, std::move(device)).release(); });
        });
    });
}

auto denoising_filter_execute(denoising_filter* filter, const denoising_request* request, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return stopped(borrowed(request->cancelled)) ? failure(Cause::cancelled, "the caller stopped the work")
                                                     : valid({{.holds = request->image != nil, .cause = Cause::missing, .reason = "is missing", .control = "image"}}).and_then([&] {
                                                           const auto output = filled(request->output).value_or(request->image);
                                                           return filter->execute({.request = *request, .output = output, .destination = direct_output(request->image, output)});
                                                       });
    });
}

auto denoising_filter_reach_read(denoising_filter* filter, denoising_guides guides, denoising_reach* reach, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return filter->reach(guides).transform([&](denoising_reach answer) { *reach = answer; }); });
}

auto denoising_filter_destroy(denoising_filter* _Nullable filter) noexcept -> void { std::ranges::for_each(filled(filter), &denoising_filter::release); }

// --- [INTERFACE]

auto denoising_interface_verify(std::uint64_t digest) noexcept -> scheduling_status { return digest == denoising_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto denoising_interface_read() noexcept -> const denoising_interface* {
#define DENOISING_ADDRESS(name) .name = denoising_##name,
    static constexpr denoising_interface functions{DENOISING_OPERATIONS(DENOISING_ADDRESS)};
#undef DENOISING_ADDRESS
    return &functions;
}

#pragma clang assume_nonnull end
