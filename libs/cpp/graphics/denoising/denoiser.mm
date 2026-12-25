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
#include <string_view>
#include <unordered_map>
#include <utility>

#include "graphics/denoising/errors.hpp"
#include "graphics/denoising/interface_digest.h"

namespace {

using graphics::denoising::boundary;
using graphics::denoising::contain;
using graphics::denoising::failure;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array planes{&metal_denoise_request::image, &metal_denoise_request::albedo, &metal_denoise_request::normal, &metal_denoise_request::output};
constexpr auto output_slot = planes.size() - 1U;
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

    auto row_size(Extent extent) const noexcept -> std::size_t { return extent.width * format.pixel_bytes(); }

    auto operator==(const Plane&) const noexcept -> bool = default;

    auto requires_snapshot(const Plane& output, Extent extent) const -> bool {
        const auto test = [&](std::size_t source_base, std::size_t output_base) {
            const auto first_row = [](NSRange row, std::size_t stride, std::size_t start) static {
                const auto distance = std::max(start, row.location) - row.location;
                return distance / stride + static_cast<std::size_t>(distance % stride >= row.length);
            };
            const auto source = NSMakeRange(source_base + offset, row_size(extent) - format.scalar_bytes);
            const auto target = NSMakeRange(output_base + output.offset, output.row_size(extent) - output.format.scalar_bytes);
            const auto height = std::size_t{extent.height};
            const auto begin = std::min(height, first_row(target, output.row_bytes, source.location));
            const auto source_end = NSMaxRange(source) + (height - 1U) * row_bytes;
            const auto distance = std::max(source_end, target.location) - target.location;
            const auto end = std::min(height, distance / output.row_bytes + static_cast<std::size_t>(distance % output.row_bytes != 0U));
            const auto intersects = [&](std::size_t row) {
                const auto written = NSMakeRange(target.location + row * output.row_bytes, target.length);
                const auto first = first_row(source, row_bytes, written.location);
                return first < height && NSIntersectionRange(written, NSMakeRange(source.location + first * row_bytes, source.length)).length != 0U;
            };
            return begin < end && (row_bytes == output.row_bytes ? intersects(begin) : std::ranges::any_of(std::views::iota(begin, end), intersects));
        };
        const auto shared_backing = [&] {
            const auto heap = buffer.heap;
            const bool shared = buffer.storageMode == MTLStorageModeShared && output.buffer.storageMode == MTLStorageModeShared;
            const auto* const source = shared ? buffer.contents : nullptr;
            const auto* const target = shared ? output.buffer.contents : nullptr;
            return heap != nil && heap == output.buffer.heap && heap.type == MTLHeapTypePlacement ? test(buffer.heapOffset, output.buffer.heapOffset)
                   : source != nullptr && target != nullptr                                       ? test(std::bit_cast<std::uintptr_t>(source), std::bit_cast<std::uintptr_t>(target))
                                                                                                  : test(buffer.gpuAddress, output.buffer.gpuAddress);
        };
        return *this != output && (buffer == output.buffer ? test(0UZ, 0UZ) : buffer.device == output.buffer.device && shared_backing());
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

auto outcome(oidn::DeviceRef& device) -> std::expected<void, metal_error> {
    const char* message = nullptr;
    const auto reported = [&](metal_status status) { return failure(message != nullptr ? message : "", status, "Open Image Denoise failed"); };
    switch (device.getError(message)) {
    case oidn::Error::None:
        return {};
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return reported(metal_status_invalid);
    case oidn::Error::UnsupportedHardware:
        return reported(metal_status_unsupported);
    case oidn::Error::OutOfMemory:
        return reported(metal_status_out_of_memory);
    case oidn::Error::Cancelled:
    case oidn::Error::Unknown:
        return reported(metal_status_failed);
    }
    return reported(metal_status_failed);
}

auto acquired(oidn::DeviceRef& device, const auto& resource, std::string_view message) -> std::expected<void, metal_error> {
    return outcome(device).and_then([&] { return resource ? std::expected<void, metal_error>{} : failure(message); });
}

auto each_slot(std::ranges::input_range auto&& slots, auto step) -> std::expected<void, metal_error> {
    return std::ranges::fold_left(slots, std::expected<void, metal_error>{}, [&](auto held, std::size_t slot) { return std::move(held).and_then([&] { return step(slot); }); });
}

struct Filter {
    std::optional<Request> committed{};
    oidn::FilterRef handle{};
    float default_scale{};
    int default_budget{};

    auto update(oidn::DeviceRef& device, const Request& request, auto import_buffer) -> std::expected<void, metal_error> {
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
        const auto bind = [&](std::size_t slot) -> std::expected<void, metal_error> {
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
        return (handle ? std::expected<void, metal_error>{} : initialize()).and_then([&] { return each_slot(std::views::indices(planes.size()) | std::views::filter(changed), bind); }).and_then([&] {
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

auto blit_failure(NSError* _Nullable error) -> std::unexpected<metal_error> {
    const auto status = [error.domain isEqualToString:MTLCommandBufferErrorDomain] && error.code == MTLCommandBufferErrorOutOfMemory ? metal_status_out_of_memory : metal_status_failed;
    const auto* const text = error.localizedDescription.UTF8String;
    return failure(text != nullptr ? text : "", status, "Metal denoising snapshot failed");
}

auto snapshot(const Plane& source, Extent extent, id<MTLBuffer> _Nullable storage, id<MTLBlitCommandEncoder> encoder) -> std::expected<Plane, metal_error> {
    constexpr auto alignment = 4UZ;
    const auto row = source.row_size(extent);
    const auto offset = source.offset % alignment;
    const auto stride = row + source.row_bytes % alignment;
    const bool contiguous = stride == source.row_bytes;
    const auto length = offset + (extent.height - 1U) * stride + row;
    const id<MTLBuffer> buffer = storage.length >= length ? storage : [encoder.device newBufferWithLength:length options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked];
    const auto allocated = buffer != nil ? std::expected<id<MTLBuffer>, metal_error>{buffer} : failure("Metal could not allocate a denoising snapshot", metal_status_out_of_memory);
    return allocated.transform([&](id<MTLBuffer> staged) {
        std::ranges::for_each(std::views::indices(contiguous ? 1UZ : std::size_t{extent.height}), [&](std::size_t y) {
            const auto start = source.offset + y * source.row_bytes;
            const auto destination = offset + y * stride;
            const auto leading = start % alignment;
            const auto rgb_end = leading + (contiguous ? length - offset : row) - source.format.scalar_bytes;
            const auto size = (rgb_end + alignment - 1U) / alignment * alignment;
            [encoder copyFromBuffer:source.buffer sourceOffset:start - leading toBuffer:staged destinationOffset:destination - leading size:size];
        });
        return Plane{.buffer = staged, .offset = offset, .row_bytes = stride, .format = source.format};
    });
}

enum class Submission : std::uint8_t { idle, pending, invalidated };

}

struct metal_denoiser {
    oidn::DeviceRef device;
    id<MTLCommandQueue> _Nonnull queue;
    std::array<id<MTLBuffer>, output_slot> snapshots{};
    std::deque<id<MTLCommandBuffer>> copies{};
    std::unordered_map<void*, oidn::BufferRef> imports{};
    std::optional<metal_error> completion_error{};
    std::array<Filter, layouts.size()> filters{};
    std::optional<NSError* _Nullable> copy_error{};
    os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    Submission submission{Submission::idle};

    metal_denoiser(oidn::DeviceRef context, id<MTLCommandQueue> command_queue)
        : device(std::move(context)), queue(command_queue) {}

    metal_denoiser(const metal_denoiser&) = delete;
    auto operator=(const metal_denoiser&) -> metal_denoiser& = delete;

    template <auto Operation, typename... Args>
    auto serialized(Args&&... arguments) {
        os_unfair_lock_lock(&lock);
        const std::unique_ptr<os_unfair_lock, std::constant_wrapper<os_unfair_lock_unlock>> held{&lock};
        return std::invoke(Operation, *this, std::forward<Args>(arguments)...);
    }

    auto complete() -> std::expected<void, metal_error> {
        const auto wait = [this] -> std::expected<void, metal_error> {
            const auto prior = std::exchange(submission, Submission::invalidated);
            device.sync();
            const auto in_flight = [](id<MTLCommandBuffer> commands) static -> std::optional<id<MTLCommandBuffer>> {
                const auto status = commands.status;
                return status >= MTLCommandBufferStatusCommitted && status < MTLCommandBufferStatusCompleted ? std::optional{commands} : std::nullopt;
            };
            std::ranges::for_each(copies | std::views::transform(in_flight) | std::views::join, [](id<MTLCommandBuffer> commands) static { [commands waitUntilCompleted]; });
            reap_copies(copies.end());
            const auto failed = std::exchange(copy_error, std::nullopt);
            submission = Submission::idle;
            auto result = contain([&] -> std::expected<void, metal_error> {
                auto denoised = outcome(device);
                return failed ? blit_failure(*failed) : std::move(denoised);
            });
            prior == Submission::invalidated || !result ? discard() : retire();
            return result;
        };
        return submission == Submission::idle ? std::expected<void, metal_error>{} : contain(wait);
    }

    auto execute(Request&& request) -> std::expected<void, metal_error> {
        auto& filter = filters[static_cast<std::size_t>(request.layout - layouts.data())];
        const auto dispatch = [&](const std::optional<id<MTLCommandBuffer>>& copy) {
            return filter.update(device, request, std::bind_front<&metal_denoiser::import_buffer>(this)).and_then([&] {
                std::ranges::for_each(copy, [&](id<MTLCommandBuffer> commands) {
                    copies.push_back(commands);
                    [commands commit];
                });
                filter.committed.emplace(std::move(request));
                submission = Submission::pending;
                filter.handle.executeAsync();
                return outcome(device);
            });
        };
        const auto ready = [&] {
            return complete().transform_error([&](metal_error cause) -> metal_error { return completion_error ? std::move(cause) : completion_error.emplace(std::move(cause)); });
        };
        const auto recover = [&](metal_error cause) {
            submission = Submission::invalidated;
            auto completion = complete();
            completion_error = std::move(completion_error).or_else([&] -> std::optional<metal_error> { return completion ? std::nullopt : std::optional{std::move(completion).error()}; });
            return cause;
        };
        const bool wait = submission == Submission::invalidated || (submission == Submission::pending && (!filter.committed || !request.same_model(*filter.committed)));
        return (wait ? ready() : std::expected<void, metal_error>{}).and_then([&] {
            return contain([&] {
                reap_copies(std::ranges::find_if(copies, [](id<MTLCommandBuffer> commands) static { return commands.status < MTLCommandBufferStatusCompleted; }));
                return record_snapshot(request).and_then(dispatch);
            }).transform_error(recover);
        });
    }

    auto sync() -> std::expected<void, metal_error> {
        auto completion = complete();
        auto earlier = std::exchange(completion_error, std::nullopt);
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

    auto import_buffer(id<MTLBuffer> buffer) -> std::expected<std::reference_wrapper<const oidn::BufferRef>, metal_error> {
        const auto [entry, inserted] = imports.try_emplace((__bridge void*)buffer);
        const auto acquire = [&] {
            entry->second = device.newBuffer(buffer);
            return acquired(device, entry->second, "Open Image Denoise could not import Metal buffer");
        };
        return (inserted ? acquire() : std::expected<void, metal_error>{}).transform([&] { return std::cref(entry->second); });
    }

    auto record_snapshot(Request& request) -> std::expected<std::optional<id<MTLCommandBuffer>>, metal_error> {
        const auto& target = *request.images[output_slot];
        std::ranges::transform(
            std::span{request.images}.first<output_slot>(), request.snapshots.begin(), [&](const auto& source) { return source && source->requires_snapshot(target, request.extent); });
        const auto record = [&] {
            const auto commands = [queue commandBuffer];
            const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
            const auto created = encoder != nil ? std::expected<id<MTLBlitCommandEncoder>, metal_error>{encoder} : failure("Metal could not encode a denoising snapshot");
            return created.and_then([&](id<MTLBlitCommandEncoder> blit) {
                auto saved = contain([&] {
                    return each_slot(std::views::indices(output_slot) | std::views::filter([&](std::size_t slot) { return request.snapshots[slot]; }), [&](std::size_t slot) {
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
        return std::ranges::contains(request.snapshots, true) ? record() : std::expected<std::optional<id<MTLCommandBuffer>>, metal_error>{};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr auto invalid = [](std::string_view message) static { return failure(message, metal_status_invalid); };

constexpr auto pixel_format(metal_pixel_format format) noexcept -> std::optional<Pixel_format> {
    switch (format) {
    case metal_pixel_format_float4:
        return Pixel_format{.rgb = oidn::Format::Float3, .scalar_bytes = sizeof(float)};
    case metal_pixel_format_half4:
        return Pixel_format{.rgb = oidn::Format::Half3, .scalar_bytes = sizeof(_Float16)};
    }
    return std::nullopt;
}

auto plane_of(const metal_denoise_plane& plane, Extent extent) -> std::expected<std::optional<Plane>, metal_error> {
    const bool present = plane.buffer != nullptr;
    const auto format = present ? pixel_format(plane.format) : std::nullopt;
    const auto read = [&](Pixel_format pixel) -> std::expected<std::optional<Plane>, metal_error> {
        const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
        const auto row = extent.width * pixel.pixel_bytes();
        const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
        const auto length = buffer.length;
        const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
        return plane.byte_offset % pixel.scalar_bytes != 0U || stride % pixel.scalar_bytes != 0U ? invalid("image offset and row stride must align to the scalar component")
               : stride < row                                                                    ? invalid("image row stride is smaller than its four-channel width")
               : !fits ? invalid("Metal buffer is smaller than the requested four-channel image")
                       : std::expected<std::optional<Plane>, metal_error>{std::in_place, std::in_place, buffer, plane.byte_offset, extent.height == 1U ? row : stride, pixel};
    };
    return format                                             ? read(*format)
           : present                                          ? invalid("unknown image format")
           : plane.byte_offset != 0U || plane.row_bytes != 0U ? invalid("image layout supplied without a Metal buffer")
                                                              : std::expected<std::optional<Plane>, metal_error>{};
}

constexpr auto filter_quality(metal_denoise_quality quality) noexcept -> std::optional<oidn::Quality> {
    switch (quality) {
    case metal_denoise_quality_fast:
        return oidn::Quality::Fast;
    case metal_denoise_quality_balanced:
        return oidn::Quality::Balanced;
    case metal_denoise_quality_high:
        return oidn::Quality::High;
    }
    return std::nullopt;
}

auto request_of(const metal_denoise_request& raw) -> std::expected<Request, metal_error> {
    const auto layout = std::ranges::find(layouts, raw.kind, &Filter_layout::kind);
    const auto quality = filter_quality(raw.quality);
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
        return each_slot(std::views::indices(planes.size()), [&](std::size_t slot) {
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

auto open_device(id<MTLCommandQueue> queue) -> std::expected<std::unique_ptr<metal_denoiser>, metal_error> {
    oidn::getError();
    auto device = oidn::newMetalDevice(queue);
    return acquired(device, device, "Open Image Denoise could not create Metal device")
        .and_then([&] {
            device.commit();
            return outcome(device);
        })
        .transform([&] { return std::make_unique<metal_denoiser>(std::move(device), queue); });
}

}

extern "C" uint64_t metal_denoiser_interface_digest() noexcept { return denoising_interface_digest; }

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept {
    const std::unique_ptr<const metal_error> owned{error != &graphics::denoising::out_of_memory_error ? error : nullptr};
}

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return boundary(error, [&] -> std::expected<void, metal_error> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        return denoiser == nullptr                              ? invalid("missing denoiser output")
               : command_queue == nullptr                       ? invalid("missing Metal command queue")
               : interface_digest != denoising_interface_digest ? invalid("denoiser interface mismatch")
                                                                : open_device((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto owner) { *denoiser = owner.release(); });
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    const auto drained = contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? owned->serialized<&metal_denoiser::sync>() : std::expected<void, metal_error>{};
    });
    const auto refusal = drained ? std::nullopt : std::optional<const metal_error&>{drained.error()};
    std::ranges::for_each(refusal, [](const metal_error& cause) static noexcept {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(cause.status), cause.message.c_str());
    });
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return boundary(error, [&] -> std::expected<void, metal_error> {
        return denoiser == nullptr  ? invalid("missing denoiser")
               : request == nullptr ? invalid("missing denoise request")
                                    : request_of(*request).and_then([denoiser](Request&& job) { return denoiser->serialized<&metal_denoiser::execute>(std::move(job)); });
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return boundary(error, [denoiser] { return denoiser != nullptr ? denoiser->serialized<&metal_denoiser::sync>() : invalid("missing denoiser"); }).error_or(metal_status_done);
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
    };
    return &table;
}
