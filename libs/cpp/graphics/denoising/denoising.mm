#include "denoising.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <OpenImageDenoise/oidn.hpp>
#include <dispatch/dispatch.h>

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
#include <future>
#include <limits>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/denoising/interface_digest.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Detail;
using graphics::scheduling::drained;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::stopped;
using graphics::scheduling::valid;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Run {
    std::mutex lock{};
    std::size_t open{1U};
    std::expected<void, Failure> outcome{};
    std::function<void(const std::expected<void, Failure>&)> report{};

    auto enter() -> void {
        const std::scoped_lock held{lock};
        ++open;
    }

    auto leave(const std::expected<void, Failure>& part) -> void {
        const auto ended = [&] {
            const std::scoped_lock held{lock};
            outcome = outcome.and_then([&] { return part; });
            return --open == 0U ? std::optional<Run&>{*this} : std::nullopt;
        }();
        std::ranges::for_each(ended, [](const Run& run) static { run.report(run.outcome); });
    }

    auto seal(std::function<void(const std::expected<void, Failure>&)> answer) -> void {
        report = std::move(answer);
        leave({});
    }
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
    _run = std::make_shared<Run>();
    return self;
}

- (id<MTLCommandBuffer> _Nullable)watched:(id<MTLCommandBuffer> _Nullable)commands {
    const auto run = self.run;
    std::ranges::for_each(filled(commands), [run](id<MTLCommandBuffer> made) {
        run->enter();
        [made addCompletedHandler:^(id<MTLCommandBuffer> done) {
            run->leave(done.status == MTLCommandBufferStatusError ? failure(done.error, "the GPU could not finish the denoising") : std::expected<void, Failure>{});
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto mebibyte = std::uint64_t{1} << 20U;
constexpr MTLResourceOptions stage_options = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;
constexpr std::array converted_formats{
    MTLPixelFormatRGBA8Unorm,
    MTLPixelFormatRGBA8Unorm_sRGB,
    MTLPixelFormatRGBA8Snorm,
    MTLPixelFormatBGRA8Unorm,
    MTLPixelFormatBGRA8Unorm_sRGB,
    MTLPixelFormatRGB10A2Unorm,
    MTLPixelFormatBGR10A2Unorm,
    MTLPixelFormatRG11B10Float,
    MTLPixelFormatRGB9E5Float,
    MTLPixelFormatRGBA16Unorm,
    MTLPixelFormatRGBA16Snorm
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [IMAGES]

enum class Slot : std::uint8_t { picture, albedo, normal };

constexpr auto plain(MTLPixelFormat format) -> bool { return format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatRGBA32Float; }

constexpr auto pixel_bytes(MTLPixelFormat format) -> std::size_t { return format == MTLPixelFormatRGBA16Float ? 4U * sizeof(_Float16) : 4U * sizeof(float); }

struct Plane {
    id<MTLBuffer> buffer;
    std::size_t offset;
    std::size_t row;
    MTLPixelFormat format;

    auto channels() const -> oidn::Format { return format == MTLPixelFormatRGBA16Float ? oidn::Format::Half3 : oidn::Format::Float3; }

    auto length(MTLSize extent) const -> std::size_t { return (extent.height - 1U) * row + extent.width * pixel_bytes(format); }

    auto meets(const Plane& other, MTLSize extent) const -> bool {
        const auto crossed = [&](std::uint64_t mine, std::uint64_t theirs) {
            return NSIntersectionRange(NSMakeRange(mine + offset, length(extent)), NSMakeRange(theirs + other.offset, other.length(extent))).length != 0U;
        };
        const auto mapped = [](id<MTLBuffer> held) static { return held.storageMode == MTLStorageModeShared ? std::bit_cast<std::uint64_t>(held.contents) : 0U; };
        return crossed(buffer.gpuAddress, other.buffer.gpuAddress) || (mapped(buffer) != 0U && mapped(other.buffer) != 0U && crossed(mapped(buffer), mapped(other.buffer)));
    }
};

struct Guide {
    Plane source;
    Plane cleaned;
    id<MTLTexture> _Nullable copied;
};

struct Copy {
    id<MTLTexture> from;
    id<MTLTexture> into;
};

struct Layout {
    Plane picture;
    bool direct;
    bool narrow;
    std::vector<std::optional<Guide>> guides;
    std::uint64_t staged;
};

// --- [NETWORKS]

struct Setup {
    denoising_kind kind;
    denoising_quality quality;
    denoising_encoding encoding;
    bool clean;
    std::optional<int> memory;
    std::size_t width;
    std::size_t height;
    std::array<MTLPixelFormat, 4> formats;

    auto operator==(const Setup&) const -> bool = default;
};

struct Network {
    Setup setup;
    oidn::FilterRef filter;
};

struct Pass {
    denoising_kind kind;
    bool clean{};
    float scale{};
    Plane image;
    std::optional<Plane> albedo{};
    std::optional<Plane> normal{};
    Plane output;
};

struct Progress {
    const std::uint32_t* _Nullable cancelled;
    double* _Nullable share;
    double done;
    double span;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IMAGES]

auto extent_of(id<MTLTexture> texture) -> MTLSize { return MTLSizeMake(texture.width, texture.height, 1U); }

auto tracked(id<MTLResource> resource) -> bool {
    return resource.hazardTrackingMode == MTLHazardTrackingModeTracked || (resource.hazardTrackingMode == MTLHazardTrackingModeDefault && resource.heap == nil);
}

auto lent(id<MTLTexture> _Nullable texture) -> std::optional<Plane> {
    const id<MTLBuffer> buffer = texture.buffer;
    const bool direct =
        buffer != nil && texture.parentTexture == nil && plain(texture.pixelFormat) && (buffer.storageMode == MTLStorageModeShared || buffer.storageMode == MTLStorageModePrivate) && tracked(buffer);
    return direct ? std::optional{Plane{.buffer = buffer, .offset = texture.bufferOffset, .row = texture.bufferBytesPerRow, .format = texture.pixelFormat}} : std::nullopt;
}

auto laid(const Plane& plane, MTLSize extent) -> std::expected<id<MTLTexture>, Failure> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:plane.format width:extent.width height:extent.height mipmapped:NO];
    descriptor.resourceOptions = stage_options;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return required([plane.buffer newTextureWithDescriptor:descriptor offset:plane.offset bytesPerRow:plane.row], nil, "Metal laid no texture over the memory of the denoiser");
}

auto grants(id<MTLTexture> texture, MTLTextureUsage usage) -> bool { return texture.usage == MTLTextureUsageUnknown || (texture.usage & usage) == usage; }

// --- [OPEN_IMAGE_DENOISE]

constexpr auto quality_of(denoising_quality quality) -> oidn::Quality {
    switch (quality) {
    case denoising_quality_fast:
        return oidn::Quality::Fast;
    case denoising_quality_balanced:
        return oidn::Quality::Balanced;
    case denoising_quality_high:
        return oidn::Quality::High;
    }
}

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

auto accepted(const denoising_request& request, id<MTLDevice> device) -> std::expected<void, Failure> {
    struct Picture {
        id<MTLTexture> _Nullable texture;
        std::string_view name;
    };

    const id<MTLTexture> image = request.image;
    const id<MTLTexture> output = request.output;
    const id<MTLTexture> written = output != nil ? output : image;
    const bool beauty = request.kind == denoising_kind_beauty;
    const std::array pictures{
        Picture{.texture = image, .name = "image"},
        Picture{.texture = output, .name = "output"},
        Picture{.texture = request.albedo, .name = "albedo"},
        Picture{.texture = request.normal, .name = "normal"}
    };
    const auto usable = [&](const Picture& picture) {
        const id<MTLTexture> texture = picture.texture;
        const auto format = texture.pixelFormat;
        return texture == nil ? std::expected<void, Failure>{}
                              : valid(
                                    {{.holds = texture.device == device, .reason = "belongs to another device than the queue", .control = picture.name},
                                        {.holds = texture.textureType == MTLTextureType2D && !texture.framebufferOnly && texture.storageMode != MTLStorageModeMemoryless,
                                            .reason = "must be a two-dimensional texture that can be copied",
                                            .control = picture.name},
                                        {.holds = plain(format) || std::ranges::contains(converted_formats, format), .reason = "has a format without three channels of color", .control = picture.name},
                                        {.holds = plain(format) || grants(texture, MTLTextureUsageShaderRead), .reason = "must be readable by shaders in this format", .control = picture.name},
                                        {.holds = plain(format) || texture != written || grants(texture, MTLTextureUsageShaderWrite),
                                            .reason = "must be writable by shaders in this format",
                                            .control = picture.name},
                                        {.holds = tracked(texture), .reason = "must be tracked by Metal, which a heap leaves off unless its descriptor asks for it", .control = picture.name},
                                        {.holds = texture.width == image.width && texture.height == image.height, .reason = "differs in size from the image", .control = picture.name}});
    };
    return stopped(borrowed(request.cancelled))
               ? failure(Cause::cancelled, "the caller stopped the work")
               : valid({{.holds = image != nil, .cause = Cause::missing, .reason = "is missing", .control = "image"},
                           {.holds = request.kind <= denoising_kind_normal, .reason = "is none this library knows", .control = "kind"},
                           {.holds = request.quality <= denoising_quality_high, .reason = "is none this library knows", .control = "quality"},
                           {.holds = request.encoding <= denoising_encoding_srgb, .reason = "is none this library knows", .control = "encoding"},
                           {.holds = request.guides <= denoising_guides_clean, .reason = "are none this library knows", .control = "guides"},
                           {.holds = output == nil || output.pixelFormat == image.pixelFormat, .reason = "has another format than the image", .control = "output"},
                           {.holds = beauty || request.albedo == nil, .reason = "guides beauty alone", .control = "albedo"},
                           {.holds = beauty || request.normal == nil, .reason = "guides beauty alone", .control = "normal"},
                           {.holds = request.albedo != nil || request.normal == nil, .cause = Cause::missing, .reason = "is missing beside the normals", .control = "albedo"},
                           {.holds = beauty || request.encoding == denoising_encoding_hdr, .reason = "belongs to beauty alone", .control = "encoding"},
                           {.holds = std::isfinite(request.input_scale) && request.input_scale >= 0.0F, .reason = "must be finite and not negative", .control = "input_scale"},
                           {.holds = beauty || lightmap(request.kind) || request.input_scale == 0.0F, .reason = "must be 0 for albedo and normals", .control = "input_scale"}})
                     .and_then([&] { return each(pictures, usable); });
}

}

// --- [FILTER] --------------------------------------------------------------------------

struct denoising_filter {
    denoising_filter(DNOWatchedQueue* queue, oidn::DeviceRef device)
        : queue_{queue},
          device_{std::move(device)},
          conversion_{[[MPSImageConversion alloc] initWithDevice:queue.queue.device
                                                        srcAlpha:MPSAlphaTypeNonPremultiplied
                                                       destAlpha:MPSAlphaTypeNonPremultiplied
                                                 backgroundColor:nullptr
                                                  conversionInfo:nullptr]} {}

    auto execute(const denoising_request& request) -> std::expected<void, Failure> {
        return accepted(request, queue_.queue.device).and_then([&] {
            const auto run = std::make_shared<Run>();
            const auto recorded = record(request, run);
            const auto wait = [&] {
                const auto answer = std::make_shared<std::promise<std::expected<void, Failure>>>();
                auto ended = answer->get_future();
                run->seal([answer](const std::expected<void, Failure>& outcome) { answer->set_value(outcome); });
                return drained(recorded, ended.get());
            };
            const auto tell = [&] -> std::expected<void, Failure> {
                const dispatch_queue_t reports = reports_;
                const auto finished = request.finished;
                void* const _Nullable context = request.context;
                run->seal([reports, finished, context](const std::expected<void, Failure>& outcome) {
                    const auto held = outcome;
                    dispatch_async(reports, ^{
                        void* _Nullable error = nullptr;
                        const auto status = reported(&error, [&] { return held; });
                        finished(context, status, error);
                    });
                });
                return {};
            };
            return recorded && request.finished != nullptr ? tell() : wait();
        });
    }

    auto reach(denoising_guides guides) -> std::expected<denoising_reach, Failure> {
        return valid({{.holds = guides <= denoising_guides_clean, .reason = "are none this library knows", .control = "guides"}}).and_then([&] {
            const std::scoped_lock held{lock_};
            settle();
            const auto pixel = device_.newBuffer(3U * sizeof(float));
            auto widest = device_.newFilter("RT");
            widest.set("quality", quality_of(denoising_quality_high));
            std::ranges::for_each(std::array{"albedo", "output"}, [&](const char* name) { widest.setImage(name, pixel, oidn::Format::Float3, 1U, 1U); });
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
    auto record(const denoising_request& request, const std::shared_ptr<Run>& run) -> std::expected<void, Failure> {
        const std::scoped_lock held{lock_};
        const auto when = [this](bool needed) { return needed ? std::optional<denoising_filter&>{*this} : std::nullopt; };
        std::ranges::for_each(when(request.cancelled != nullptr || request.share != nullptr), &denoising_filter::settle);
        queue_.run = run;
        const auto attempted = [&](bool narrow) { return arrange(request, narrow).and_then([&](const Layout& layout) { return encode(request, layout); }); };
        const auto narrowed = [&] {
            stages_ = {};
            return attempted(true);
        };
        auto outcome = contain([&] { return attempted(false).or_else([&](Failure refused) { return refused.cause == Cause::out_of_memory ? narrowed() : std::unexpected{std::move(refused)}; }); });
        queue_.run = std::make_shared<Run>();
        std::ranges::for_each(when(!outcome), &denoising_filter::settle);
        std::ranges::for_each(when(!outcome && outcome.error().cause != Cause::cancelled), [](denoising_filter& filter) static { filter.networks_ = {}; });
        return outcome;
    }

    auto settle() -> void {
        device_.sync();
        std::ignore = device_.getError();
    }

    // --- [ARRANGEMENT]

    auto arrange(const denoising_request& request, bool narrow) -> std::expected<Layout, Failure> {
        const id<MTLTexture> image = request.image;
        const id<MTLTexture> target = request.output != nil ? request.output : image;
        const auto extent = extent_of(image);
        const auto place = lent(target);
        const auto crosses = [&](const std::optional<Plane>& other) { return place && other && other->meets(*place, extent); };
        const bool direct = place && (image == target || !crosses(lent(image)));
        const bool filtered = request.guides == denoising_guides_filtered;
        auto kept = std::exchange(stages_, {});
        const auto stored = [](id<MTLTexture> texture) static { return plain(texture.pixelFormat) ? texture.pixelFormat : MTLPixelFormatRGBA16Float; };
        const auto guide = [&](const auto& given) -> std::expected<std::optional<Guide>, Failure> {
            const auto slot = given.first;
            const id<MTLTexture> texture = given.second;
            const auto own = lent(texture);
            const bool readable = own && !(direct && crosses(own));
            const auto through = [&](const Plane& made) { return std::optional{Guide{.source = readable ? *own : made, .cleaned = made, .copied = readable ? nil : texture}}; };
            return texture == nil          ? std::expected<std::optional<Guide>, Failure>{}
                   : readable && !filtered ? std::expected<std::optional<Guide>, Failure>{Guide{.source = *own, .cleaned = *own, .copied = nil}}
                                           : stage(kept, slot, texture, narrow && grants(texture, MTLTextureUsageShaderRead) ? MTLPixelFormatRGBA16Float : stored(texture)).transform(through);
        };
        const std::array<std::pair<Slot, id<MTLTexture> _Nullable>, 2> guides{{{Slot::albedo, request.albedo}, {Slot::normal, request.normal}}};
        return (direct ? std::expected<Plane, Failure>{*place} : stage(kept, Slot::picture, image, stored(image))).and_then([&](const Plane& picture) {
            return traverse(guides, guide).transform([&](std::vector<std::optional<Guide>> placed) {
                const auto staged = std::ranges::fold_left(stages_, std::uint64_t{}, [](std::uint64_t sum, id<MTLBuffer> _Nullable held) static { return sum + held.length; });
                return Layout{.picture = picture, .direct = direct, .narrow = narrow, .guides = std::move(placed), .staged = staged};
            });
        });
    }

    auto stage(std::array<id<MTLBuffer> _Nullable, 3>& kept, Slot slot, id<MTLTexture> texture, MTLPixelFormat format) -> std::expected<Plane, Failure> {
        const auto index = std::to_underlying(slot);
        const auto row = graphics::scheduling::aligned(texture.width * pixel_bytes(format), [texture.device minimumLinearTextureAlignmentForPixelFormat:format]);
        const auto length = row * texture.height;
        const bool fits = kept[index].length / 2U <= length && length <= kept[index].length;
        const auto make = [&] {
            kept[index] = nil;
            return graphics::scheduling::buffer({.device = texture.device}, length, stage_options);
        };
        return (fits ? std::expected<id<MTLBuffer>, Failure>{kept[index]} : make()).transform([&](id<MTLBuffer> made) {
            stages_[index] = made;
            return Plane{.buffer = made, .offset = 0U, .row = row, .format = format};
        });
    }

    // --- [ENCODING]

    auto copy(std::span<const Copy> pairs) -> std::expected<void, Failure> {
        return required([queue_ commandBuffer], nil, "Metal gave the denoiser no command buffer").transform([&](id<MTLCommandBuffer> commands) {
            std::ranges::for_each(pairs, [&](const Copy& pair) {
                const auto exact = [&] {
                    const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
                    [encoder copyFromTexture:pair.from toTexture:pair.into];
                    [encoder endEncoding];
                };
                const auto converted = [&] { [conversion_ encodeToCommandBuffer:commands sourceTexture:pair.from destinationTexture:pair.into]; };
                pair.from.pixelFormat == pair.into.pixelFormat ? exact() : converted();
            });
            [commands commit];
        });
    }

    auto encode(const denoising_request& request, const Layout& layout) -> std::expected<void, Failure> {
        const id<MTLTexture> image = request.image;
        const id<MTLTexture> target = request.output != nil ? request.output : image;
        const auto& [picture, direct, _, guides, _] = layout;
        const auto when = [](bool needed, auto step) static { return needed ? step() : std::expected<void, Failure>{}; };
        const auto cleaned = [](const Guide& guide) static { return guide.cleaned; };
        const auto first = [&](denoising_kind kind, const std::optional<Guide>& guide) {
            return request.guides == denoising_guides_filtered ? guide.transform([kind](const Guide& held) { return Pass{.kind = kind, .image = held.source, .output = held.cleaned}; }) : std::nullopt;
        };
        const std::array<std::optional<Pass>, 3> stated{
            first(denoising_kind_albedo, guides[0]),
            first(denoising_kind_normal, guides[1]),
            Pass{
                .kind = request.kind,
                .clean = request.guides != denoising_guides_noisy && guides[0].has_value(),
                .scale = request.input_scale,
                .image = picture,
                .albedo = guides[0].transform(cleaned),
                .normal = guides[1].transform(cleaned),
                .output = picture
            }
        };
        const auto passes = stated | std::views::join | std::ranges::to<std::vector>();
        const auto span = 1.0 / static_cast<double>(passes.size());
        const auto extent = extent_of(image);
        const auto staged = [extent](const Guide& guide) {
            const id<MTLTexture> from = guide.copied;
            return laid(guide.source, extent).transform([from](id<MTLTexture> into) { return Copy{.from = from, .into = into}; });
        };
        const auto carried = direct && image != target ? std::optional{Copy{.from = image, .into = target}} : std::nullopt;
        auto outside = guides | std::views::join | std::views::filter([](const Guide& guide) static { return guide.copied != nil; }) | std::ranges::to<std::vector>();
        outside.append_range(direct ? std::nullopt : std::optional{Guide{.source = picture, .cleaned = picture, .copied = image}});
        return committed(request, passes.back(), layout)
            .and_then([&](const oidn::FilterRef&) { return traverse(outside, staged); })
            .and_then([&](std::vector<Copy> pairs) {
                pairs.append_range(carried);
                return when(!pairs.empty(), [&] { return copy(pairs); });
            })
            .and_then([&] {
                return each(std::views::enumerate(passes), [&](const auto& entry) {
                    const auto& [index, pass] = entry;
                    return perform(request, pass, layout, Progress{.cancelled = request.cancelled, .share = request.share, .done = static_cast<double>(index) * span, .span = span});
                });
            })
            .and_then([&] { return when(!direct, [&] { return laid(picture, extent).and_then([&](id<MTLTexture> over) { return copy(std::array{Copy{.from = over, .into = target}}); }); }); });
    }

    auto perform(const denoising_request& request, const Pass& pass, const Layout& layout, Progress progress) -> std::expected<void, Failure> {
        const bool followed = progress.cancelled != nullptr || progress.share != nullptr;
        return committed(request, pass, layout).and_then([&](oidn::FilterRef filter) {
            filter.setProgressMonitorFunction(followed ? static_cast<oidn::ProgressMonitorFunction>(advanced) : nullptr, &progress);
            followed ? filter.execute() : filter.executeAsync();
            return answered(device_);
        });
    }

    auto committed(const denoising_request& request, const Pass& pass, const Layout& layout) -> std::expected<oidn::FilterRef, Failure> {
        const id<MTLTexture> image = request.image;
        constexpr auto format = [](const Plane& plane) static { return plane.format; };
        const bool bounded = request.memory >= mebibyte;
        const auto left = std::saturating_sub(request.memory, layout.staged) / mebibyte;
        const bool filled = bounded && left == 0U;
        const Setup setup{
            .kind = pass.kind,
            .quality = request.quality,
            .encoding = pass.kind == denoising_kind_beauty ? request.encoding : denoising_encoding_hdr,
            .clean = pass.clean,
            .memory = request.memory != 0U ? std::optional{std::saturating_cast<int>(left)} : std::nullopt,
            .width = image.width,
            .height = image.height,
            .formats = {pass.image.format, pass.albedo.transform(format).value_or(MTLPixelFormatInvalid), pass.normal.transform(format).value_or(MTLPixelFormatInvalid), pass.output.format}
        };
        const auto room = [](bool holds) static { return holds ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "the copies of the textures fill the memory stated"); };
        return room(!filled || layout.narrow).and_then([&] { return network(setup); }).and_then([&](oidn::FilterRef filter) {
            const auto bind = [&](const char* name, const Plane& plane) {
                filter.setImage(name, device_.newBuffer(plane.buffer), plane.channels(), setup.width, setup.height, plane.offset, pixel_bytes(plane.format), plane.row);
            };
            const auto bind_image = [&] {
                switch (pass.kind) {
                case denoising_kind_beauty:
                case denoising_kind_lightmap:
                case denoising_kind_directional_lightmap:
                    return bind("color", pass.image);
                case denoising_kind_albedo:
                    return bind("albedo", pass.image);
                case denoising_kind_normal:
                    return bind("normal", pass.image);
                }
            };
            const auto built = [&] {
                filter.commit();
                return answered(device_);
            };
            bind_image();
            std::ranges::for_each(pass.albedo, std::bind_front(bind, "albedo"));
            std::ranges::for_each(pass.normal, std::bind_front(bind, "normal"));
            bind("output", pass.output);
            filter.set("inputScale", pass.scale > 0.0F ? pass.scale : std::numeric_limits<float>::quiet_NaN());
            return room(!filled)
                .and_then(built)
                .transform_error(
                    [&](const Failure& refused) { return bounded && layout.narrow && refused.cause == Cause::out_of_memory ? exceeding(request.memory, layout.staged, least(filter)) : refused; })
                .transform([&] { return filter; });
        });
    }

    auto least(oidn::FilterRef filter) -> std::uint64_t {
        const auto exceeds = [&](int mebibytes) {
            filter.set("maxMemoryMB", mebibytes + 1);
            filter.commit();
            return device_.getError() != oidn::Error::None;
        };
        const auto sizes = std::views::indices(std::saturating_cast<int>(queue_.queue.device.recommendedMaxWorkingSetSize / mebibyte));
        return (static_cast<std::uint64_t>(std::ranges::distance(sizes.begin(), std::ranges::partition_point(sizes, exceeds))) + 1U) * mebibyte;
    }

    auto network(const Setup& setup) -> std::expected<oidn::FilterRef, Failure> {
        auto& held = networks_[std::to_underlying(setup.kind)];
        const auto make = [&] {
            held.reset();
            settle();
            auto filter = device_.newFilter(lightmap(setup.kind) ? "RTLightmap" : "RT");
            const auto light = [&](denoising_kind kind) { return setup.kind == kind ? std::optional<oidn::FilterRef&>{filter} : std::nullopt; };
            filter.set("quality", quality_of(setup.quality));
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

    DNOWatchedQueue* queue_;
    oidn::DeviceRef device_;
    MPSImageConversion* conversion_;
    dispatch_queue_t reports_{dispatch_queue_create("denoising.reports", DISPATCH_QUEUE_SERIAL)};
    std::mutex lock_{};
    std::array<std::optional<Network>, denoising_kind_normal + 1U> networks_{};
    std::array<id<MTLBuffer> _Nullable, 3> stages_{};
};

// --- [COMPOSITION] ---------------------------------------------------------------------

auto denoising_filter_create(METAL_OBJECT(MTLCommandQueue) queue, denoising_filter* _Nullable* _Nonnull filter, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return valid({{.holds = queue != nil, .reason = "a denoiser needs a command queue"}}).and_then([&] {
            DNOWatchedQueue* const watched = [[DNOWatchedQueue alloc] initWithQueue:queue];
            std::ignore = oidn::getError();
            auto device = oidn::newMetalDevice(static_cast<id>(watched));
            device.commit();
            return answered(device).transform([&] { *filter = std::make_unique<denoising_filter>(watched, std::move(device)).release(); });
        });
    });
}

auto denoising_filter_execute(denoising_filter* filter, const denoising_request* request, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return filter->execute(*request); });
}

auto denoising_filter_reach_read(denoising_filter* filter, denoising_guides guides, denoising_reach* reach, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return filter->reach(guides).transform([&](denoising_reach answer) { *reach = answer; }); });
}

auto denoising_filter_destroy(denoising_filter* _Nullable filter) noexcept -> void {
    constexpr auto release = [](void* _Nullable held) static { const std::unique_ptr<denoising_filter> owned{static_cast<denoising_filter*>(held)}; };
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0U), filter, release);
}

auto denoising_interface_resolve(std::uint64_t expected_digest) noexcept -> const denoising_interface* _Nullable {
#define DENOISING_ADDRESS(name, ...) .name = denoising_##name,
    static constexpr denoising_interface functions{DENOISING_OPERATIONS(DENOISING_ADDRESS)};
#undef DENOISING_ADDRESS
    return expected_digest == denoising_interface_digest ? &functions : nullptr;
}

#pragma clang assume_nonnull end
