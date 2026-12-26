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
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <unordered_map>
#include <utility>

#include "graphics/denoising/interface_digest.h"
#include "graphics/denoising/status.hpp"
#include "graphics/scheduling/transients.hpp"

namespace {

using graphics::denoising::Cause;
using graphics::denoising::Failure;
using graphics::denoising::report_status;
using graphics::scheduling::aligned;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::required;
using graphics::scheduling::target_of;
using graphics::scheduling::valid;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array planes{&metal_denoise_request::image, &metal_denoise_request::albedo, &metal_denoise_request::normal, &metal_denoise_request::output};
constexpr auto output_slot = planes.size() - 1U;
constexpr auto mebibyte = 1UZ << 20U;
constexpr auto blit_alignment = 4UZ;
constexpr MTLResourceOptions snapshot_options = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;
constexpr auto timeout_nanoseconds = std::int64_t{60} * NSEC_PER_SEC;
constexpr auto ldr_flags = std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_ldr_linear;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [IMAGE_PLANES]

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

    auto overlaps(const Plane& output, Extent extent) const -> bool {
        const id<MTLHeap> heap = buffer.heap;
        const auto ranges_overlap = [&](std::uint64_t source, std::uint64_t target) {
            return NSIntersectionRange(NSMakeRange(source + offset, length(extent)), NSMakeRange(target + output.offset, output.length(extent))).length != 0U;
        };
        const auto shared_address = [](const Plane& plane) static { return plane.buffer.storageMode == MTLStorageModeShared ? std::bit_cast<std::uint64_t>(plane.buffer.contents) : 0U; };
        return ranges_overlap(buffer.gpuAddress, output.buffer.gpuAddress)
               || (heap != nil && heap == output.buffer.heap && heap.type == MTLHeapTypePlacement && ranges_overlap(buffer.heapOffset, output.buffer.heapOffset))
               || (shared_address(*this) != 0U && shared_address(output) != 0U && ranges_overlap(shared_address(*this), shared_address(output)));
    }
};

// --- [FILTER_CONFIGURATION]

struct Boolean_option {
    const char* name;
    std::uint32_t flags;
    bool inverted{};

    constexpr auto value(std::uint32_t flags_set) const noexcept -> bool { return ((flags_set & flags) != 0U) != inverted; }
};

constexpr std::array beauty_options{
    Boolean_option{.name = "hdr", .flags = ldr_flags, .inverted = true},
    Boolean_option{.name = "srgb", .flags = metal_denoise_flags_ldr_srgb},
    Boolean_option{.name = "cleanAux", .flags = metal_denoise_flags_clean_aux}
};
constexpr std::array lightmap_options{Boolean_option{.name = "directional", .flags = metal_denoise_flags_directional}};

struct Filter_variant {
    metal_denoise_kind kind;
    const char* filter;
    const char* input;
    std::span<const Boolean_option> options{};

    constexpr auto flags() const noexcept -> std::uint32_t {
        return std::ranges::fold_left(options, std::uint32_t{}, [](auto flags, const Boolean_option& option) static { return flags | option.flags; });
    }
};

constexpr std::array filter_variants{
    Filter_variant{.kind = metal_denoise_kind_beauty, .filter = "RT", .input = "color", .options = beauty_options},
    Filter_variant{.kind = metal_denoise_kind_lightmap, .filter = "RTLightmap", .input = "color", .options = lightmap_options},
    Filter_variant{.kind = metal_denoise_kind_albedo, .filter = "RT", .input = "albedo"},
    Filter_variant{.kind = metal_denoise_kind_normal, .filter = "RT", .input = "normal"}
};

struct Settings {
    std::optional<int> memory_budget_mib;
    oidn::Quality quality;
    std::uint32_t flags;

    auto operator==(const Settings&) const noexcept -> bool = default;
};

struct Request {
    std::array<std::optional<Plane>, planes.size()> images{};
    const Filter_variant* layout;
    Extent extent;
    Settings settings;
    std::optional<float> scale;
    std::array<std::size_t, output_slot> snapshot_sizes{};

    auto plan_input_snapshots() -> std::expected<void, Failure> {
        const auto& target = *images[output_slot];
        std::ranges::transform(std::views::indices(output_slot), snapshot_sizes.begin(), [&](std::size_t slot) {
            const auto& source = images[slot];
            const bool copy = source && (slot != 0U || *source != target) && source->overlaps(target, extent);
            return copy ? aligned(source->offset % blit_alignment + source->length(extent), blit_alignment) : 0UZ;
        });
        const auto limit = settings.memory_budget_mib.value_or(0);
        const auto bytes = std::ranges::fold_left(snapshot_sizes, 0UZ, [&](std::size_t sum, std::size_t size) {
            const auto footprint = size > 0U && limit > 0 ? [target.buffer.device heapBufferSizeAndAlignWithLength:size options:snapshot_options].size : 0UZ;
            return std::saturating_add(sum, std::max(size, footprint));
        });
        const auto remaining = std::saturating_sub(static_cast<std::size_t>(limit) * mebibyte, bytes) / mebibyte;
        settings.memory_budget_mib = settings.memory_budget_mib ? std::optional{static_cast<int>(remaining)} : std::nullopt;
        return limit > 0 && remaining == 0U ? failure(Cause::out_of_memory, "the denoising budget cannot hold the input snapshots and filter") : std::expected<void, Failure>{};
    }
};

// --- [OIDN_FILTER]

auto read_oidn_error(oidn::DeviceRef& device) -> std::expected<void, Failure> {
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

auto require_oidn_resource(oidn::DeviceRef& device, const auto& resource, std::string_view message) -> std::expected<void, Failure> {
    return read_oidn_error(device).and_then([&] { return resource ? std::expected<void, Failure>{} : failure(Cause::failed, std::string{message}); });
}

struct Filter {
    std::optional<Request> committed{};
    oidn::FilterRef handle{};
    float default_scale{};
    int default_budget{};

    auto update(oidn::DeviceRef& device, const Request& request, auto import_buffer) -> std::expected<void, Failure> {
        const auto initialize = [&] {
            handle = device.newFilter(request.layout->filter);
            return require_oidn_resource(device, handle, "Open Image Denoise could not create filter").and_then([&] {
                default_scale = handle.get<float>("inputScale");
                default_budget = handle.get<int>("maxMemoryMB");
                return read_oidn_error(device);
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
                return read_oidn_error(device);
            };
            const auto attach = [&](const oidn::BufferRef& buffer) {
                handle.setImage(name, buffer, image->format.rgb, request.extent.width, request.extent.height, image->offset, image->format.pixel_bytes(), image->row_bytes);
                return read_oidn_error(device);
            };
            return image ? import_buffer(image->buffer).and_then(attach) : remove();
        };
        const auto commit = [&] {
            handle.commit();
            return read_oidn_error(device);
        };
        return (handle ? std::expected<void, Failure>{} : initialize()).and_then([&] { return each(std::views::indices(planes.size()) | std::views::filter(changed), bind); }).and_then([&] {
            const auto settings = committed && committed->settings == request.settings ? std::nullopt : std::optional<const Settings&>{request.settings};
            const auto scale = request.scale == committed.and_then(&Request::scale) ? std::nullopt : std::optional{request.scale.value_or(default_scale)};
            std::ranges::for_each(settings, [&](const Settings& next) {
                handle.set("quality", next.quality);
                handle.set("maxMemoryMB", next.memory_budget_mib.value_or(default_budget));
                std::ranges::for_each(request.layout->options, [&](const Boolean_option& option) { handle.set(option.name, option.value(next.flags)); });
            });
            std::ranges::for_each(scale, [&](float next) { handle.set("inputScale", next); });
            return settings || scale ? read_oidn_error(device).and_then(commit) : commit();
        });
    }
};

// --- [ASYNC_EXECUTION]

auto copy_plane(const Plane& source, std::size_t size, id<MTLBuffer> _Nullable storage, id<MTLBlitCommandEncoder> encoder) -> std::expected<Plane, Failure> {
    const auto leading = source.offset % blit_alignment;
    const auto available = storage != nil ? std::expected<id<MTLBuffer>, Failure>{storage} : graphics::scheduling::buffer(encoder.device, size, snapshot_options);
    return available.transform([&](id<MTLBuffer> staged) {
        [encoder copyFromBuffer:source.buffer sourceOffset:source.offset - leading toBuffer:staged destinationOffset:0U size:size];
        return Plane{.buffer = staged, .offset = leading, .row_bytes = source.row_bytes, .format = source.format};
    });
}

struct Pending_request {
    Request request;
    dispatch_time_t deadline{dispatch_time(DISPATCH_TIME_NOW, timeout_nanoseconds)};
    dispatch_semaphore_t _Nonnull submission_signal{dispatch_semaphore_create(0)};
    dispatch_group_t _Nonnull completion_group{dispatch_group_create()};
    id<MTLCommandBuffer> _Nullable snapshot_commands{};
    std::expected<void, Failure> submission_result{};
    std::expected<void, Failure> completion_result{};
};

struct Oidn_context {
    oidn::DeviceRef device;
    id<MTLCommandQueue> _Nonnull queue;
    Filter filter{};
    std::unordered_map<void*, oidn::BufferRef> imports{};

    auto execute(Pending_request& pending) -> std::expected<void, Failure> {
        auto& request = pending.request;
        const auto reusable = [&](const Request& prior) {
            return prior.layout == request.layout && prior.snapshot_sizes == request.snapshot_sizes && prior.settings.memory_budget_mib == request.settings.memory_budget_mib;
        };
        const auto replace = [&] {
            filter = {};
            imports.clear();
            return encode_snapshots(request);
        };
        return (filter.committed && reusable(*filter.committed) ? encode_snapshots(request) : replace()).and_then([&](const std::optional<id<MTLCommandBuffer>>& copy) {
            return filter.update(device, request, std::bind_front<&Oidn_context::import_buffer>(this)).and_then([&] {
                filter.committed.emplace(std::move(request));
                pending.snapshot_commands = copy.value_or(nil);
                [pending.snapshot_commands commit];
                filter.handle.executeAsync();
                return read_oidn_error(device);
            });
        });
    }

    auto complete(const Pending_request& pending) -> std::expected<void, Failure> {
        [pending.snapshot_commands waitUntilCompleted];
        device.sync();
        const auto filtered = read_oidn_error(device);
        const auto copied =
            pending.snapshot_commands.status == MTLCommandBufferStatusError ? failure(pending.snapshot_commands.error, "Metal could not snapshot a denoiser input") : std::expected<void, Failure>{};
        auto result = graphics::scheduling::drained(pending.submission_result, graphics::scheduling::drained(copied, filtered));
        const auto& committed_request = filter.committed;
        std::erase_if(imports, [&](const auto& entry) {
            return !result || !committed_request || !std::ranges::contains(committed_request->images | std::views::join, (__bridge id<MTLBuffer>)entry.first, &Plane::buffer);
        });
        return std::move(result).transform_error([&](Failure cause) {
            filter = {};
            return cause;
        });
    }

    auto import_buffer(id<MTLBuffer> buffer) -> std::expected<std::reference_wrapper<const oidn::BufferRef>, Failure> {
        const auto [entry, inserted] = imports.try_emplace((__bridge void*)buffer);
        const auto acquire = [&] {
            entry->second = device.newBuffer(buffer);
            return require_oidn_resource(device, entry->second, "Open Image Denoise could not import Metal buffer");
        };
        return (inserted ? acquire() : std::expected<void, Failure>{}).transform([&] { return std::cref(entry->second); });
    }

    auto encode_snapshots(Request& request) -> std::expected<std::optional<id<MTLCommandBuffer>>, Failure> {
        const auto copy = [&](std::size_t slot) { return request.snapshot_sizes[slot] > 0U; };
        auto slots = std::views::indices(output_slot) | std::views::filter(copy);
        const auto record = [&] {
            const auto commands = [queue commandBuffer];
            const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
            return required(encoder, nil, "Metal could not encode a denoising snapshot").and_then([&](id<MTLBlitCommandEncoder> blit) {
                auto saved = contain([&] {
                    return each(slots, [&](std::size_t slot) {
                        auto& plane = *request.images[slot];
                        const auto storage = filter.committed ? filter.committed->images[slot]->buffer : nil;
                        return copy_plane(plane, request.snapshot_sizes[slot], storage, blit).transform([&](Plane staged) { plane = std::move(staged); });
                    });
                });
                [blit endEncoding];
                return std::move(saved).transform([&] { return std::optional<id<MTLCommandBuffer>>{commands}; });
            });
        };
        return !slots.empty() ? record() : std::expected<std::optional<id<MTLCommandBuffer>>, Failure>{};
    }
};

}

// --- [DENOISER_HANDLE]

struct metal_denoiser {
    Oidn_context context;
    dispatch_queue_t _Nonnull completion{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::unique_ptr<Pending_request> active{};
    std::timed_mutex lock{};

    explicit metal_denoiser(Oidn_context owner)
        : context{std::move(owner)} {
        dispatch_queue_set_specific(completion, this, this, nullptr);
    }

    template <auto Operation, typename... Args>
    auto with_exclusive_access(Args&&... arguments) -> std::expected<void, Failure> {
        const auto run = [&] -> std::expected<void, Failure> {
            const std::unique_lock held{lock, std::chrono::nanoseconds{timeout_nanoseconds}};
            return held ? std::invoke(Operation, *this, std::forward<Args>(arguments)...) : failure(Cause::endless, "a previous denoiser call is still waiting for the GPU");
        };
        return dispatch_get_specific(this) == nullptr ? run() : failure(Cause::invalid, "the denoiser cannot wait for its own queue");
    }

    auto execute(Request&& request) -> std::expected<void, Failure> {
        return sync().and_then([&] -> std::expected<void, Failure> {
            active = std::make_unique<Pending_request>(Pending_request{.request = std::move(request)});
            auto* const work = active.get();
            auto* const owner = &context;
            dispatch_group_async(work->completion_group, completion, ^{
                work->submission_result = contain([&] { return owner->execute(*work); });
                dispatch_semaphore_signal(work->submission_signal);
                work->completion_result = contain([&] { return owner->complete(*work); });
            });
            const auto failed = [&] {
                const auto submission = work->submission_result;
                const auto drained = sync();
                return active ? graphics::scheduling::drained(submission, drained) : drained;
            };
            const auto submitted = [&] { return work->submission_result ? std::expected<void, Failure>{} : failed(); };
            return dispatch_semaphore_wait(work->submission_signal, work->deadline) == 0 ? submitted() : failure(Cause::endless, "the GPU queue has not accepted the denoising work");
        });
    }

    auto sync() -> std::expected<void, Failure> {
        const auto settle = [&] -> std::expected<void, Failure> {
            return dispatch_group_wait(active->completion_group, active->deadline) == 0 ? std::move(std::exchange(active, {})->completion_result)
                                                                                        : failure(Cause::endless, "the GPU is still denoising");
        };
        return active ? settle() : std::expected<void, Failure>{};
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REQUEST_DECODING]

constexpr auto invalid = [](std::string_view message) static { return failure(Cause::invalid, std::string{message}); };

constexpr std::array formats{Pixel_format{.rgb = oidn::Format::Float3, .scalar_bytes = sizeof(float)}, Pixel_format{.rgb = oidn::Format::Half3, .scalar_bytes = sizeof(_Float16)}};
constexpr std::array qualities{oidn::Quality::Fast, oidn::Quality::Balanced, oidn::Quality::High};

static_assert(metal_pixel_format_half4 + 1U == formats.size() && metal_denoise_quality_high + 1U == qualities.size());

constexpr auto decode_enum(const auto& values, auto code) noexcept -> std::optional<std::ranges::range_value_t<decltype(values)>> {
    const auto index = std::size_t{std::to_underlying(code)};
    return index < values.size() ? std::optional{values[index]} : std::nullopt;
}

auto decode_plane(const metal_denoise_plane& plane, Extent extent, id<MTLDevice> device) -> std::expected<std::optional<Plane>, Failure> {
    const bool present = plane.buffer != nullptr;
    const auto format = decode_enum(formats, plane.format);
    const auto read = [&] {
        const auto pixel = *format;
        const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
        const auto row = extent.width * pixel.pixel_bytes();
        const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
        const auto length = buffer.length;
        const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
        return valid({{.holds = buffer.device == device, .reason = "the denoiser and image buffer belong to different Metal devices"},
                         {.holds = plane.byte_offset % pixel.scalar_bytes == 0U && stride % pixel.scalar_bytes == 0U, .reason = "image offset and row stride must align to the scalar component"},
                         {.holds = stride >= row, .reason = "image row stride is smaller than its four-channel width"},
                         {.holds = fits, .reason = "Metal buffer is smaller than the requested four-channel image"}})
            .transform([&] { return std::optional<Plane>{std::in_place, buffer, plane.byte_offset, extent.height == 1U ? row : stride, pixel}; });
    };
    return valid({{.holds = plane.reserved == 0U, .reason = "reserved bits must be zero"},
                     {.holds = !present || format.has_value(), .reason = "unknown image format"},
                     {.holds = present || (plane.byte_offset == 0U && plane.row_bytes == 0U), .reason = "image layout supplied without a Metal buffer"}})
        .and_then([&] { return present ? read() : std::expected<std::optional<Plane>, Failure>{}; });
}

auto decode_request(const metal_denoise_request& raw, id<MTLDevice> device) -> std::expected<Request, Failure> {
    const auto layout = std::ranges::find(filter_variants, raw.kind, &Filter_variant::kind);
    const auto quality = decode_enum(qualities, raw.quality);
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
            .settings = {.memory_budget_mib = default_budget ? std::nullopt : std::optional{static_cast<int>(raw.memory_budget_mib)}, .quality = *quality, .flags = flags},
            .scale = scale
        };
        return each(std::views::indices(planes.size()),
            [&](std::size_t slot) { return decode_plane(raw.*planes[slot], request.extent, device).transform([&](std::optional<Plane> image) { request.images[slot] = std::move(image); }); })
            .and_then([&] {
                request.images[output_slot] = request.images[output_slot].or_else([&] { return request.images.front(); });
                return request.plan_input_snapshots();
            })
            .transform([&] { return std::move(request); });
    };
    return valid({{.holds = raw.reserved == 0U, .reason = "reserved bits must be zero"},
                     {.holds = raw.image.buffer != nullptr, .reason = "missing input image"},
                     {.holds = raw.width > 0U && raw.height > 0U, .reason = "empty image"},
                     {.holds = std::in_range<int>(raw.width) && std::in_range<int>(raw.height), .reason = "image dimensions exceed filter coordinates"},
                     {.holds = quality.has_value(), .reason = "unknown filter quality"},
                     {.holds = layout != filter_variants.end(), .reason = "unknown filter kind"},
                     {.holds = std::isfinite(raw.input_scale) && raw.input_scale >= 0.0F, .reason = "input scale must be finite and nonnegative"},
                     {.holds = default_budget || std::in_range<int>(raw.memory_budget_mib), .reason = "scratch memory budget is out of range"},
                     {.holds = layout != filter_variants.end() && (flags & ~layout->flags()) == 0U, .reason = "unsupported flags for filter"},
                     {.holds = (flags & ldr_flags) != ldr_flags, .reason = "conflicting LDR encoding flags"},
                     {.holds = beauty || (!albedo && !normal), .reason = "only beauty accepts guides"},
                     {.holds = !normal || albedo, .reason = "normal guide requires albedo"},
                     {.holds = albedo || (flags & metal_denoise_flags_clean_aux) == 0U, .reason = "clean guides require albedo"},
                     {.holds = beauty || raw.kind == metal_denoise_kind_lightmap || raw.input_scale == 0.0F, .reason = "auxiliary filters do not take an input scale"}})
        .and_then(read);
}

// --- [DEVICE_LIFETIME]

auto open_device(id<MTLCommandQueue> queue) -> std::expected<std::unique_ptr<metal_denoiser>, Failure> {
    oidn::getError();
    auto device = oidn::newMetalDevice(queue);
    return require_oidn_resource(device, device, "Open Image Denoise could not create Metal device")
        .and_then([&] {
            device.commit();
            return read_oidn_error(device);
        })
        .transform([&] { return std::make_unique<metal_denoiser>(Oidn_context{.device = std::move(device), .queue = queue}); });
}

constexpr auto release_denoiser = [](void* const context) static noexcept {
    const std::unique_ptr<metal_denoiser> owned{static_cast<metal_denoiser*>(context)};
    const std::unique_lock held{owned->lock};
    std::ignore = owned->sync().or_else([](const Failure& cause) static -> std::expected<void, Failure> {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser: %{public}s", cause.message.c_str());
        return {};
    });
};

}

// --- [ERROR_REPORTING]

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept { const std::unique_ptr<const metal_error> owned{error}; }

// --- [DENOISING]

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return report_status(target_of(error), [&] -> std::expected<void, Failure> {
        std::ranges::for_each(target_of(denoiser), [](metal_denoiser* _Nullable& into) static { into = nullptr; });
        const auto create = [&] {
            return interface_digest == denoising_interface_digest ? open_device((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto owner) { *denoiser = owner.release(); })
                                                                  : invalid("denoiser interface mismatch");
        };
        const auto* const missing = denoiser == nullptr ? "missing denoiser output" : "missing Metal command queue";
        return denoiser != nullptr && command_queue != nullptr ? create() : invalid(missing);
    });
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    std::ranges::for_each(target_of(denoiser), [](metal_denoiser& owner) static {
        const bool outstanding = dispatch_get_specific(&owner) != nullptr || (owner.active && dispatch_group_wait(owner.active->completion_group, owner.active->deadline) != 0);
        const auto release = outstanding ? dispatch_async_f : dispatch_sync_f;
        release(owner.completion, &owner, release_denoiser);
    });
}

extern "C" void metal_denoiser_retire(metal_denoiser* _Nullable denoiser, void* _Nullable context, metal_denoiser_completion completion) noexcept {
    const auto retired = [=] {
        const auto worker = denoiser->completion;
        dispatch_async_f(worker, denoiser, release_denoiser);
        dispatch_async_f(worker, context, completion);
    };
    denoiser != nullptr ? retired() : completion(context);
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return report_status(target_of(error), [&] -> std::expected<void, Failure> {
        const auto submit = [&] {
            return decode_request(*request, denoiser->context.queue.device).and_then([denoiser](Request&& job) { return denoiser->with_exclusive_access<&metal_denoiser::execute>(std::move(job)); });
        };
        const auto* const missing = denoiser == nullptr ? "missing denoiser" : "missing denoise request";
        return denoiser != nullptr && request != nullptr ? submit() : invalid(missing);
    });
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return report_status(target_of(error), [denoiser] { return denoiser != nullptr ? denoiser->with_exclusive_access<&metal_denoiser::sync>() : invalid("missing denoiser"); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        .retire = metal_denoiser_retire,
    };
    return &table;
}
