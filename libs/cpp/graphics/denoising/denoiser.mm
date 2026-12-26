#include "graphics/denoising/denoiser.h"

#import <Foundation/NSError.h>
#import <Foundation/NSRange.h>
#import <Metal/MTLBlitCommandEncoder.h>
#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLHeap.h>
#include <OpenImageDenoise/oidn.hpp>
#include <dispatch/dispatch.h>
#include <os/lock.h>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <unordered_map>
#include <utility>

#include "graphics/denoising/errors.hpp"
#include "graphics/denoising/interface_digest.h"

namespace {

using graphics::denoising::answered;
using graphics::denoising::Cause;
using graphics::denoising::Failure;
using graphics::scheduling::aligned;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::required;
using graphics::scheduling::target_of;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array planes{&metal_denoise_request::image, &metal_denoise_request::albedo, &metal_denoise_request::normal, &metal_denoise_request::output};
constexpr auto output_slot = planes.size() - 1U;
constexpr auto patience = std::int64_t{60} * NSEC_PER_SEC;
constexpr auto ldr_flags = std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_ldr_linear;

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    auto operator==(const Extent&) const noexcept -> bool = default;
};

struct Pixel_format {
    oidn::Format rgb;
    std::uint32_t scalar_bytes;

    constexpr auto pixel_bytes() const noexcept -> std::size_t { return 4UZ * scalar_bytes; }

    auto operator==(const Pixel_format&) const noexcept -> bool = default;
};

struct Plane {
    id<MTLBuffer> _Nonnull buffer;
    std::size_t offset;
    std::size_t row_bytes;
    Pixel_format format;

    auto operator==(const Plane&) const noexcept -> bool = default;

    auto length(Extent extent) const noexcept -> std::size_t { return (extent.height - 1U) * row_bytes + extent.width * format.pixel_bytes() - format.scalar_bytes; }

    auto shares_storage(const Plane& output, Extent extent) const -> bool {
        const id<MTLHeap> heap = buffer.heap;
        const auto meets = [&](std::uint64_t source, std::uint64_t target) {
            return NSIntersectionRange(NSMakeRange(source + offset, length(extent)), NSMakeRange(target + output.offset, output.length(extent))).length != 0U;
        };
        const auto address = [](const Plane& plane) static { return plane.buffer.storageMode == MTLStorageModeShared ? std::bit_cast<std::uint64_t>(plane.buffer.contents) : 0U; };
        return *this != output
               && (meets(buffer.gpuAddress, output.buffer.gpuAddress)
                   || (heap != nil && heap == output.buffer.heap && heap.type == MTLHeapTypePlacement && meets(buffer.heapOffset, output.buffer.heapOffset))
                   || (address(*this) != 0U && address(output) != 0U && meets(address(*this), address(output))));
    }
};

struct Toggle {
    const char* name;
    std::uint32_t flags;
    bool inverted{};

    constexpr auto value(std::uint32_t flags_set) const noexcept -> bool { return ((flags_set & flags) != 0U) != inverted; }
};

constexpr std::array beauty_options{
    Toggle{.name = "hdr", .flags = ldr_flags, .inverted = true}, Toggle{.name = "srgb", .flags = metal_denoise_flags_ldr_srgb}, Toggle{.name = "cleanAux", .flags = metal_denoise_flags_clean_aux}
};
constexpr std::array lightmap_options{Toggle{.name = "directional", .flags = metal_denoise_flags_directional}};

struct Filter_layout {
    metal_denoise_kind kind;
    const char* filter;
    const char* input;
    std::span<const Toggle> options{};

    constexpr auto flags() const noexcept -> std::uint32_t {
        return std::ranges::fold_left(options, std::uint32_t{}, [](auto flags, const Toggle& option) static { return flags | option.flags; });
    }
};

constexpr std::array layouts{
    Filter_layout{.kind = metal_denoise_kind_beauty, .filter = "RT", .input = "color", .options = beauty_options},
    Filter_layout{.kind = metal_denoise_kind_lightmap, .filter = "RTLightmap", .input = "color", .options = lightmap_options},
    Filter_layout{.kind = metal_denoise_kind_albedo, .filter = "RT", .input = "albedo"},
    Filter_layout{.kind = metal_denoise_kind_normal, .filter = "RT", .input = "normal"}
};

struct Settings {
    std::optional<int> memory_budget_mib;
    oidn::Quality quality;
    std::uint32_t flags;

    auto operator==(const Settings&) const noexcept -> bool = default;
};

struct Request {
    std::array<std::optional<Plane>, planes.size()> images{};
    const Filter_layout* layout;
    Extent extent;
    Settings settings;
    std::optional<float> scale;
    std::array<bool, output_slot> snapshots{};

    auto same_model(const Request& other) const noexcept -> bool {
        const auto format = [](const auto& image) static { return image.transform(&Plane::format); };
        return extent == other.extent && settings == other.settings && std::ranges::equal(images, other.images, {}, format, format);
    }
};

auto outcome(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto reported = [&](Cause cause) { return failure(cause, message != nullptr ? message : "Open Image Denoise failed"); };
    switch (device.getError(message)) {
    case oidn::Error::None:
        return {};
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return reported(Cause::invalid);
    case oidn::Error::UnsupportedHardware:
        return reported(Cause::unsupported);
    case oidn::Error::OutOfMemory:
        return reported(Cause::out_of_memory);
    case oidn::Error::Cancelled:
    case oidn::Error::Unknown:
        return reported(Cause::failed);
    }
    return reported(Cause::failed);
}

auto acquired(oidn::DeviceRef& device, const auto& resource, std::string_view message) -> std::expected<void, Failure> {
    return outcome(device).and_then([&] { return resource ? std::expected<void, Failure>{} : failure(Cause::failed, std::string{message}); });
}

struct Filter {
    std::optional<Request> committed{};
    oidn::FilterRef handle{};
    float default_scale{};
    int default_budget{};

    auto update(oidn::DeviceRef& device, const Request& request, auto import_buffer) -> std::expected<void, Failure> {
        const auto initialize = [&] {
            handle = device.newFilter(request.layout->filter);
            return acquired(device, handle, "Open Image Denoise could not create filter").and_then([&] {
                default_scale = handle.get<float>("inputScale");
                default_budget = handle.get<int>("maxMemoryMB");
                return outcome(device);
            });
        };
        const auto changed = [&](std::size_t slot) {
            return committed ? committed->images[slot] != request.images[slot] || (request.images[slot] && committed->extent != request.extent) : request.images[slot].has_value();
        };
        const std::array names{request.layout->input, "albedo", "normal", "output"};
        const auto bind = [&](std::size_t slot) -> std::expected<void, Failure> {
            const auto* const name = names[slot];
            const auto& image = request.images[slot];
            const auto remove = [&] {
                handle.unsetImage(name);
                return outcome(device);
            };
            const auto attach = [&](const oidn::BufferRef& buffer) {
                handle.setImage(name, buffer, image->format.rgb, request.extent.width, request.extent.height, image->offset, image->format.pixel_bytes(), image->row_bytes);
                return outcome(device);
            };
            return image ? import_buffer(image->buffer).and_then(attach) : remove();
        };
        const auto commit = [&] {
            handle.commit();
            return outcome(device);
        };
        return (handle ? std::expected<void, Failure>{} : initialize()).and_then([&] { return each(std::views::indices(planes.size()) | std::views::filter(changed), bind); }).and_then([&] {
            const auto settings = committed && committed->settings == request.settings ? std::nullopt : std::optional<const Settings&>{request.settings};
            const auto scale = request.scale == committed.and_then(&Request::scale) ? std::nullopt : std::optional{request.scale.value_or(default_scale)};
            std::ranges::for_each(settings, [&](const Settings& next) {
                handle.set("quality", next.quality);
                handle.set("maxMemoryMB", next.memory_budget_mib.value_or(default_budget));
                std::ranges::for_each(request.layout->options, [&](const Toggle& option) { handle.set(option.name, option.value(next.flags)); });
            });
            std::ranges::for_each(scale, [&](float next) { handle.set("inputScale", next); });
            return settings || scale ? outcome(device).and_then(commit) : commit();
        });
    }
};

auto snapshot(const Plane& source, Extent extent, id<MTLBuffer> _Nullable storage, id<MTLBlitCommandEncoder> encoder) -> std::expected<Plane, Failure> {
    constexpr auto alignment = 4UZ;
    const auto leading = source.offset % alignment;
    const auto size = aligned(leading + source.length(extent), alignment);
    const id<MTLBuffer> buffer = storage.length >= size ? storage : [encoder.device newBufferWithLength:size options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked];
    return required(buffer, nil, "Metal could not allocate a denoising snapshot", Cause::out_of_memory).transform([&](id<MTLBuffer> staged) {
        [encoder copyFromBuffer:source.buffer sourceOffset:source.offset - leading toBuffer:staged destinationOffset:0U size:size];
        return Plane{.buffer = staged, .offset = leading, .row_bytes = source.row_bytes, .format = source.format};
    });
}

auto cause_of(NSError* _Nullable error) -> Cause {
    return [error.domain isEqualToString:MTLCommandBufferErrorDomain] && error.code == MTLCommandBufferErrorOutOfMemory ? Cause::out_of_memory : Cause::failed;
}

enum class Submission : std::uint8_t { idle, pending, invalidated, endless };

}

struct metal_denoiser {
    oidn::DeviceRef device;
    id<MTLCommandQueue> _Nonnull queue;
    id<MTLBuffer> _Nonnull landing;
    dispatch_group_t _Nonnull flying{dispatch_group_create()};
    std::array<id<MTLBuffer>, output_slot> snapshots{};
    std::deque<id<MTLCommandBuffer>> copies{};
    std::unordered_map<void*, oidn::BufferRef> imports{};
    std::optional<Failure> completion_error{};
    std::array<Filter, layouts.size()> filters{};
    std::optional<NSError* _Nullable> copy_error{};
    os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    Submission submission{Submission::idle};

    metal_denoiser(oidn::DeviceRef context, id<MTLCommandQueue> command_queue, id<MTLBuffer> landed)
        : device(std::move(context)), queue(command_queue), landing(landed) {}

    metal_denoiser(const metal_denoiser&) = delete;
    auto operator=(const metal_denoiser&) -> metal_denoiser& = delete;

    template <auto Operation, typename... Args>
    auto serialized(Args&&... arguments) {
        os_unfair_lock_lock(&lock);
        const std::unique_ptr<os_unfair_lock, std::constant_wrapper<os_unfair_lock_unlock>> held{&lock};
        return std::invoke(Operation, *this, std::forward<Args>(arguments)...);
    }

    auto commit(id<MTLCommandBuffer> commands) const -> void {
        const dispatch_group_t group = flying;
        dispatch_group_enter(group);
        [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
            dispatch_group_leave(group);
        }];
        [commands commit];
    }

    auto follow(id<MTLBuffer> output) const -> std::expected<void, Failure> {
        const id<MTLCommandBuffer> commands = [queue commandBuffer];
        const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
        return required(encoder, nil, "Metal could not follow the denoiser").transform([&](id<MTLBlitCommandEncoder> blit) {
            [blit copyFromBuffer:output sourceOffset:0U toBuffer:landing destinationOffset:0U size:landing.length];
            [blit endEncoding];
            commit(commands);
        });
    }

    auto complete() -> std::expected<void, Failure> {
        const auto settle = [this](Submission prior) -> std::expected<void, Failure> {
            device.sync();
            reap_copies(copies.end());
            const auto failed = std::exchange(copy_error, std::nullopt);
            submission = Submission::idle;
            auto result = contain([&] -> std::expected<void, Failure> {
                auto denoised = outcome(device);
                return failed ? failure(*failed, "Metal denoising snapshot failed", cause_of(*failed)) : std::move(denoised);
            });
            const bool reusable = result && prior == Submission::pending;
            reusable ? retire() : discard();
            return result;
        };
        const auto wait = [&] -> std::expected<void, Failure> {
            const auto prior = std::exchange(submission, Submission::endless);
            const bool landed = dispatch_group_wait(flying, dispatch_time(DISPATCH_TIME_NOW, prior == Submission::endless ? 0 : patience)) == 0;
            return landed ? settle(prior) : failure(Cause::endless, "the GPU has not finished denoising. Another program may hold it");
        };
        return submission == Submission::idle ? std::expected<void, Failure>{} : contain(wait);
    }

    auto drained() -> std::expected<void, Failure> {
        return complete().transform_error([&](Failure cause) {
            completion_error = std::move(completion_error).or_else([&] { return submission == Submission::endless ? std::nullopt : std::optional{cause}; });
            return cause;
        });
    }

    auto execute(Request&& request) -> std::expected<void, Failure> {
        auto& filter = filters[static_cast<std::size_t>(request.layout - layouts.data())];
        const auto dispatch = [&](const std::optional<id<MTLCommandBuffer>>& copy) {
            return filter.update(device, request, std::bind_front<&metal_denoiser::import_buffer>(this)).and_then([&] {
                std::ranges::for_each(copy, [&](id<MTLCommandBuffer> commands) {
                    copies.push_back(commands);
                    commit(commands);
                });
                filter.committed.emplace(std::move(request));
                submission = Submission::pending;
                filter.handle.executeAsync();
                const auto followed = follow(filter.committed->images[output_slot]->buffer);
                return outcome(device).and_then([&] { return followed; });
            });
        };
        const auto recover = [&](Failure cause) {
            submission = Submission::invalidated;
            return drained().transform([&] { return cause; }).value_or(cause);
        };
        const bool wait = submission == Submission::pending ? !filter.committed || !request.same_model(*filter.committed) : submission != Submission::idle;
        return (wait ? drained() : std::expected<void, Failure>{}).and_then([&] {
            return contain([&] {
                reap_copies(std::ranges::find_if(copies, [](id<MTLCommandBuffer> commands) static { return commands.status < MTLCommandBufferStatusCompleted; }));
                return record_snapshot(request).and_then(dispatch);
            }).transform_error(recover);
        });
    }

    auto sync() -> std::expected<void, Failure> {
        auto completion = complete();
        auto earlier = submission == Submission::endless ? std::nullopt : std::exchange(completion_error, std::nullopt);
        return earlier ? std::unexpected{std::move(*earlier)} : std::move(completion);
    }

    auto discard() -> void {
        std::ranges::fill(filters, Filter{});
        imports.clear();
        snapshots.fill(nil);
    }

    auto retire() -> void {
        const auto replaced = [&](const Request& request) {
            return std::ranges::any_of(std::views::indices(output_slot), [&](std::size_t slot) { return request.snapshots[slot] && request.images[slot]->buffer != snapshots[slot]; });
        };
        std::ranges::replace_if(filters, [&](const Filter& filter) { return filter.committed.transform(replaced).value_or(false); }, Filter{});
        auto active = filters | std::views::transform(&Filter::committed) | std::views::join | std::views::transform(&Request::images) | std::views::join | std::views::join;
        const auto used = [&](id<MTLBuffer> buffer) { return std::ranges::contains(active, buffer, &Plane::buffer); };
        std::erase_if(imports, [&](const auto& entry) { return !used((__bridge id<MTLBuffer>)entry.first); });
        std::ranges::for_each(snapshots, [&](id<MTLBuffer> __strong& storage) { storage = used(storage) ? storage : nil; });
    }

    auto reap_copies(std::deque<id<MTLCommandBuffer>>::iterator first_pending) -> void {
        const auto status_of = [](id<MTLCommandBuffer> commands) static { return commands.status; };
        copy_error = copy_error.or_else([&]->std::optional<NSError* _Nullable> {
            const auto failed = std::ranges::find(std::ranges::subrange(copies.begin(), first_pending), MTLCommandBufferStatusError, status_of);
            return failed != first_pending ? std::optional<NSError* _Nullable>{(*failed).error} : std::nullopt;
        });
        copies.erase(copies.begin(), first_pending);
    }

    auto import_buffer(id<MTLBuffer> buffer) -> std::expected<std::reference_wrapper<const oidn::BufferRef>, Failure> {
        const auto [entry, inserted] = imports.try_emplace((__bridge void*)buffer);
        const auto acquire = [&] {
            entry->second = device.newBuffer(buffer);
            return acquired(device, entry->second, "Open Image Denoise could not import Metal buffer");
        };
        return (inserted ? acquire() : std::expected<void, Failure>{}).transform([&] { return std::cref(entry->second); });
    }

    auto record_snapshot(Request& request) -> std::expected<std::optional<id<MTLCommandBuffer>>, Failure> {
        const auto& target = *request.images[output_slot];
        std::ranges::transform(std::span{request.images}.first<output_slot>(), request.snapshots.begin(), [&](const auto& source) { return source && source->shares_storage(target, request.extent); });
        const auto record = [&] {
            const auto commands = [queue commandBuffer];
            const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
            return required(encoder, nil, "Metal could not encode a denoising snapshot").and_then([&](id<MTLBlitCommandEncoder> blit) {
                auto saved = contain([&] {
                    return each(std::views::indices(output_slot) | std::views::filter([&](std::size_t slot) { return request.snapshots[slot]; }), [&](std::size_t slot) {
                        auto& plane = *request.images[slot];
                        return import_buffer(plane.buffer).and_then([&](const oidn::BufferRef&) { return snapshot(plane, request.extent, snapshots[slot], blit); }).transform([&](Plane staged) {
                            snapshots[slot] = staged.buffer;
                            plane = std::move(staged);
                        });
                    });
                });
                [blit endEncoding];
                return std::move(saved).transform([&] { return std::optional<id<MTLCommandBuffer>>{commands}; });
            });
        };
        return std::ranges::contains(request.snapshots, true) ? record() : std::expected<std::optional<id<MTLCommandBuffer>>, Failure>{};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr auto invalid = [](std::string_view message) static { return failure(Cause::invalid, std::string{message}); };

constexpr std::array formats{Pixel_format{.rgb = oidn::Format::Float3, .scalar_bytes = sizeof(float)}, Pixel_format{.rgb = oidn::Format::Half3, .scalar_bytes = sizeof(_Float16)}};
constexpr std::array qualities{oidn::Quality::Fast, oidn::Quality::Balanced, oidn::Quality::High};

static_assert(metal_pixel_format_half4 + 1U == formats.size() && metal_denoise_quality_high + 1U == qualities.size());

constexpr auto coded(const auto& values, auto code) noexcept -> std::optional<std::ranges::range_value_t<decltype(values)>> {
    const auto index = std::size_t{std::to_underlying(code)};
    return index < values.size() ? std::optional{values[index]} : std::nullopt;
}

auto plane_of(const metal_denoise_plane& plane, Extent extent) -> std::expected<std::optional<Plane>, Failure> {
    const bool present = plane.buffer != nullptr;
    const auto format = present ? coded(formats, plane.format) : std::nullopt;
    const auto read = [&](Pixel_format pixel) -> std::expected<std::optional<Plane>, Failure> {
        const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
        const auto row = extent.width * pixel.pixel_bytes();
        const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
        const auto length = buffer.length;
        const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
        return plane.byte_offset % pixel.scalar_bytes != 0U || stride % pixel.scalar_bytes != 0U ? invalid("image offset and row stride must align to the scalar component")
               : stride < row                                                                    ? invalid("image row stride is smaller than its four-channel width")
               : !fits ? invalid("Metal buffer is smaller than the requested four-channel image")
                       : std::expected<std::optional<Plane>, Failure>{std::in_place, std::in_place, buffer, plane.byte_offset, extent.height == 1U ? row : stride, pixel};
    };
    return format                                             ? read(*format)
           : present                                          ? invalid("unknown image format")
           : plane.byte_offset != 0U || plane.row_bytes != 0U ? invalid("image layout supplied without a Metal buffer")
                                                              : std::expected<std::optional<Plane>, Failure>{};
}

auto request_of(const metal_denoise_request& raw) -> std::expected<Request, Failure> {
    const auto layout = std::ranges::find(layouts, raw.kind, &Filter_layout::kind);
    const auto quality = coded(qualities, raw.quality);
    const auto flags = std::to_underlying(raw.flags);
    const bool default_budget = raw.memory_budget_mib == UINT32_MAX;
    const bool albedo = raw.albedo.buffer != nullptr;
    const bool normal = raw.normal.buffer != nullptr;
    const bool beauty = raw.kind == metal_denoise_kind_beauty;
    const auto read = [&] {
        const auto scale = raw.input_scale > 0.0F ? std::optional{raw.input_scale} : std::nullopt;
        Request request{
            .layout = std::to_address(layout),
            .extent = {.width = raw.width, .height = raw.height},
            .settings =
                {.memory_budget_mib = default_budget ? std::nullopt : std::optional{static_cast<int>(raw.memory_budget_mib)},
                    .quality = *quality,
                    .flags = normal ? flags : flags & ~std::uint32_t{metal_denoise_flags_clean_aux}},
            .scale = scale
        };
        return each(std::views::indices(planes.size()), [&](std::size_t slot) {
            return plane_of(raw.*planes[slot], request.extent).transform([&](std::optional<Plane> image) { request.images[slot] = std::move(image); });
        }).transform([&] {
            request.images[output_slot] = request.images[output_slot].or_else([&] { return request.images.front(); });
            return std::move(request);
        });
    };
    return raw.reserved != 0U                                                             ? invalid("reserved bits must be zero")
           : raw.image.buffer == nullptr                                                  ? invalid("missing input image")
           : raw.width == 0U || raw.height == 0U                                          ? invalid("empty image")
           : !quality                                                                     ? invalid("unknown filter quality")
           : layout == layouts.end()                                                      ? invalid("unknown filter kind")
           : !std::isfinite(raw.input_scale) || raw.input_scale < 0.0F                    ? invalid("input scale must be finite and nonnegative")
           : !default_budget && !std::in_range<int>(raw.memory_budget_mib)                ? invalid("scratch memory budget is out of range")
           : (flags & ~layout->flags()) != 0U                                             ? invalid("unsupported flags for filter")
           : (flags & ldr_flags) == ldr_flags                                             ? invalid("conflicting LDR encoding flags")
           : !beauty && (albedo || normal)                                                ? invalid("only beauty accepts guides")
           : normal && !albedo                                                            ? invalid("normal guide requires albedo")
           : !albedo && (flags & metal_denoise_flags_clean_aux) != 0U                     ? invalid("clean guides require albedo")
           : !beauty && raw.kind != metal_denoise_kind_lightmap && raw.input_scale > 0.0F ? invalid("auxiliary filters do not take an input scale")
                                                                                          : read();
}

auto open_device(id<MTLCommandQueue> queue) -> std::expected<std::unique_ptr<metal_denoiser>, Failure> {
    oidn::getError();
    auto device = oidn::newMetalDevice(queue);
    return acquired(device, device, "Open Image Denoise could not create Metal device")
        .and_then([&] {
            device.commit();
            return outcome(device);
        })
        .and_then([&] {
            const id<MTLBuffer> landing = [queue.device newBufferWithLength:sizeof(std::uint32_t) options:MTLResourceStorageModePrivate];
            return required(landing, nil, "Metal could not allocate a buffer to follow the denoiser", Cause::out_of_memory);
        })
        .transform([&](id<MTLBuffer> landing) { return std::make_unique<metal_denoiser>(std::move(device), queue, landing); });
}

}

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept { const std::unique_ptr<const metal_error> owned{error}; }

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return answered(target_of(error), [&] -> std::expected<void, Failure> {
        std::ranges::for_each(target_of(denoiser), [](metal_denoiser* _Nullable& into) static { into = nullptr; });
        return denoiser == nullptr                              ? invalid("missing denoiser output")
               : command_queue == nullptr                       ? invalid("missing Metal command queue")
               : interface_digest != denoising_interface_digest ? invalid("denoiser interface mismatch")
                                                                : open_device((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto owner) { *denoiser = owner.release(); });
    });
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    const auto drained = contain([denoiser] {
        std::unique_ptr<metal_denoiser> owned{denoiser};
        auto settled = owned ? owned->serialized<&metal_denoiser::sync>() : std::expected<void, Failure>{};
        std::ignore = owned && owned->submission == Submission::endless ? owned.release() : nullptr;
        return settled;
    });
    std::ignore = drained.or_else([](const Failure& cause) static -> std::expected<void, Failure> {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser: %{public}s", cause.message.c_str());
        return {};
    });
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return answered(target_of(error), [&] -> std::expected<void, Failure> {
        return denoiser == nullptr  ? invalid("missing denoiser")
               : request == nullptr ? invalid("missing denoise request")
                                    : request_of(*request).and_then([denoiser](Request&& job) { return denoiser->serialized<&metal_denoiser::execute>(std::move(job)); });
    });
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return answered(target_of(error), [denoiser] { return denoiser != nullptr ? denoiser->serialized<&metal_denoiser::sync>() : invalid("missing denoiser"); });
}

extern "C" const metal_denoiser_interface* metal_denoiser_interface_read() noexcept {
    static constexpr metal_denoiser_interface table{
        .digest = denoising_interface_digest,
        .error_message_read = metal_error_message_read,
        .error_destroy = metal_error_destroy,
        .create = metal_denoiser_create,
        .destroy = metal_denoiser_destroy,
        .execute = metal_denoiser_execute,
        .sync = metal_denoiser_sync,
        .illumination_filter_create = metal_illumination_filter_create,
        .illumination_filter_destroy = metal_illumination_filter_destroy,
        .illumination_filter_encode = metal_illumination_filter_encode,
        .fx_spatial_descriptor_create = metal_fx_spatial_descriptor_create,
        .fx_temporal_descriptor_create = metal_fx_temporal_descriptor_create,
    };
    return &table;
}
