#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <OpenImageDenoise/oidn.hpp>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>

#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::Failure;

struct Pixel_format {
    oidn::Format rgb;
    std::size_t component;

    auto operator==(const Pixel_format&) const -> bool = default;
};

struct Plane {
    void* _Nullable buffer{};
    std::size_t offset{};
    std::size_t row_bytes{};
    Pixel_format format{};

    auto operator==(const Plane&) const -> bool = default;
};

struct Settings {
    oidn::Quality quality;
    metal_denoise_flags flags;
    std::uint32_t scale;
    int memory_budget_mib;

    auto operator==(const Settings&) const -> bool = default;
};

struct Filter {
    metal_denoise_kind kind;
    const char* name;
    const char* primary;
    std::uint32_t flags;
    bool guides{};
    bool scales{};
};

constexpr auto ldr_encodings = std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_ldr_linear;
constexpr std::array filters{
    Filter{.kind = metal_denoise_kind_beauty, .name = "RT", .primary = "color", .flags = ldr_encodings | metal_denoise_flags_clean_aux, .guides = true, .scales = true},
    Filter{.kind = metal_denoise_kind_lightmap, .name = "RTLightmap", .primary = "color", .flags = metal_denoise_flags_directional, .guides = false, .scales = true},
    Filter{.kind = metal_denoise_kind_albedo, .name = "RT", .primary = "albedo", .flags = 0U},
    Filter{.kind = metal_denoise_kind_normal, .name = "RT", .primary = "normal", .flags = 0U}
};

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    auto operator==(const Extent&) const -> bool = default;
};

struct Binding {
    Plane plane{};
    oidn::BufferRef storage{};
};

struct Configuration {
    Extent extent;
    Settings settings;
    std::array<Binding, 4U> images{};
};

struct Lane {
    oidn::FilterRef filter{};
    std::optional<Configuration> configured{};
};

}

struct metal_denoiser {
    id<MTLDevice> metal_device;
    oidn::DeviceRef device;
    std::mutex mutex{};
    std::array<Lane, filters.size()> lanes{};
    bool pending{};
};

namespace {

auto invalid(std::string_view message) -> std::unexpected<Failure> { return std::unexpected{Failure{.status = metal_status_invalid, .message = std::string{message}}}; }

auto checked(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    const auto status = [error] {
        switch (error) {
        case oidn::Error::None:
            return metal_status_done;
        case oidn::Error::InvalidArgument:
        case oidn::Error::InvalidOperation:
            return metal_status_invalid;
        case oidn::Error::UnsupportedHardware:
            return metal_status_unsupported;
        case oidn::Error::OutOfMemory:
            return metal_status_out_of_memory;
        case oidn::Error::Cancelled:
        case oidn::Error::Unknown:
            return metal_status_failed;
        }
        return metal_status_failed;
    }();
    return status == metal_status_done ? std::expected<void, Failure>{}
                                       : std::unexpected{Failure{.status = status, .message = std::string{message != nullptr && *message != '\0' ? message : "Open Image Denoise failed"}}};
}

constexpr auto format_of(metal_pixel_format format) noexcept -> std::optional<Pixel_format> {
    switch (format) {
    case metal_pixel_format_float4:
        return Pixel_format{.rgb = oidn::Format::Float3, .component = sizeof(float)};
    case metal_pixel_format_half4:
        return Pixel_format{.rgb = oidn::Format::Half3, .component = sizeof(_Float16)};
    }
    return std::nullopt;
}

constexpr auto quality_of(metal_denoise_quality quality) noexcept -> std::optional<oidn::Quality> {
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

auto settings_of(const metal_denoise_request& request, const Filter& spec) -> std::expected<Settings, Failure> {
    const auto quality = quality_of(request.quality);
    const bool albedo = request.albedo.buffer != nullptr;
    const bool normal = request.normal.buffer != nullptr;
    const auto scale = request.input_scale > 0.0F ? request.input_scale : std::numeric_limits<float>::quiet_NaN();
    return request.reserved != 0U                                              ? invalid("reserved bits must be zero")
           : request.image.buffer == nullptr                                   ? invalid("missing input image")
           : request.width == 0U || request.height == 0U                       ? invalid("empty image")
           : !quality                                                          ? invalid("unknown filter quality")
           : (request.flags & ~spec.flags) != 0U                               ? invalid("unsupported flags for filter")
           : (request.flags & ldr_encodings) == ldr_encodings                  ? invalid("conflicting LDR encoding flags")
           : !spec.guides && (albedo || normal)                                ? invalid("only beauty accepts guides")
           : !albedo && normal                                                 ? invalid("normal guide requires albedo")
           : !albedo && (request.flags & metal_denoise_flags_clean_aux) != 0U  ? invalid("clean guides require albedo")
           : !std::isfinite(request.input_scale) || request.input_scale < 0.0F ? invalid("input scale must be finite and nonnegative")
           : !spec.scales && request.input_scale != 0.0F                       ? invalid("auxiliary filters do not take an input scale")
           : !std::in_range<int>(request.memory_budget_mib)
               ? invalid("scratch memory budget is out of range")
               : std::expected<Settings, Failure>{Settings{
                     .quality = *quality,
                     .flags = request.flags,
                     .scale = std::bit_cast<std::uint32_t>(scale),
                     .memory_budget_mib = request.memory_budget_mib > 0U ? static_cast<int>(request.memory_budget_mib) : -1
                 }};
}

auto plane_of(const metal_denoise_plane& plane, Extent extent, id<MTLDevice> device) -> std::expected<Plane, Failure> {
    const auto decode = [&] -> std::expected<Plane, Failure> {
        const auto format = format_of(plane.format);
        const auto layout = [&](Pixel_format pixel) -> std::expected<Plane, Failure> {
            const auto buffer = (__bridge id<MTLBuffer>)plane.buffer;
            const auto row = std::size_t{extent.width} * 4U * pixel.component;
            const auto stride = plane.row_bytes == 0U ? row : plane.row_bytes;
            const auto length = buffer.length;
            const bool fits = plane.byte_offset <= length && row <= length - plane.byte_offset && extent.height - 1U <= (length - plane.byte_offset - row) / stride;
            return buffer.device != device                                                       ? invalid("Metal buffer belongs to a different device")
                   : buffer.hazardTrackingMode != MTLHazardTrackingModeTracked                   ? invalid("Metal buffer requires tracked hazards")
                   : plane.byte_offset % pixel.component != 0U || stride % pixel.component != 0U ? invalid("image offset and row stride must align to the scalar component")
                   : stride < row                                                                ? invalid("image row stride is smaller than its four-channel width")
                   : !fits ? invalid("Metal buffer is smaller than the requested four-channel image")
                           : std::expected<Plane, Failure>{Plane{.buffer = plane.buffer, .offset = plane.byte_offset, .row_bytes = stride, .format = pixel}};
        };
        return format ? layout(*format) : invalid("unknown image format");
    };
    return plane.buffer != nullptr ? decode() : plane.byte_offset != 0U || plane.row_bytes != 0U ? invalid("image layout supplied without a Metal buffer") : std::expected<Plane, Failure>{};
}

auto apply(oidn::FilterRef& filter, const Filter& spec, const Settings& settings, const std::optional<Configuration>& previous) -> void {
    const auto flagged = [&settings](metal_denoise_flags flag) { return (settings.flags & flag) != 0U; };
    const auto set = [&]<typename Value>(
                         const char* name, Value value, bool changed) { std::ranges::for_each(changed ? std::optional{value} : std::nullopt, [&](Value next) { filter.set(name, next); }); };
    set("quality", settings.quality, !previous || previous->settings.quality != settings.quality);
    set("maxMemoryMB", settings.memory_budget_mib, !previous || previous->settings.memory_budget_mib != settings.memory_budget_mib);
    set("inputScale", std::bit_cast<float>(settings.scale), spec.scales && (!previous || previous->settings.scale != settings.scale));
    const bool changed = !previous || previous->settings.flags != settings.flags;
    set("hdr", (settings.flags & ldr_encodings) == 0U, spec.guides && changed);
    set("srgb", flagged(metal_denoise_flags_ldr_srgb), spec.guides && changed);
    set("cleanAux", flagged(metal_denoise_flags_clean_aux), spec.guides && changed);
    set("directional", flagged(metal_denoise_flags_directional), spec.kind == metal_denoise_kind_lightmap && changed);
}

auto synchronize(metal_denoiser& denoiser) -> std::expected<void, Failure> {
    const auto drain = [&] {
        denoiser.device.sync();
        denoiser.pending = false;
        return checked(denoiser.device);
    };
    return denoiser.pending ? drain() : std::expected<void, Failure>{};
}

auto execute(metal_denoiser& denoiser, Lane& lane, const metal_denoise_request& request, const Filter& spec, const Settings& settings) -> std::expected<void, Failure> {
    const Extent extent{.width = request.width, .height = request.height};
    const auto submit = [&](const std::array<Plane, 4U>& planes) -> std::expected<void, Failure> {
        auto& filter = lane.filter ? lane.filter : (lane.filter = denoiser.device.newFilter(spec.name));
        const auto commit = [&] {
            filter.commit();
            return checked(denoiser.device);
        };
        const bool unchanged = lane.configured && lane.configured->extent == extent && lane.configured->settings == settings
                               && std::ranges::equal(planes, lane.configured->images, std::ranges::equal_to{}, std::identity{}, &Binding::plane);
        const auto bind = [&] {
            const auto previous = std::exchange(lane.configured, std::nullopt);
            const auto slots = std::views::indices(spec.guides ? planes.size() : 2U);
            const std::array names{spec.primary, "output", "albedo", "normal"};
            Configuration next{.extent = extent, .settings = settings};
            const auto import = [&](std::size_t slot, void* _Nullable address) -> oidn::BufferRef {
                const auto matches = [address](const Binding& binding) { return binding.plane.buffer == address; };
                const auto imported = std::span{next.images}.first(slot);
                const auto shared = std::ranges::find_if(imported, matches);
                const auto cached = previous ? std::ranges::find_if(previous->images, matches) : decltype(previous->images.begin()){};
                return shared != imported.end() ? shared->storage : previous && cached != previous->images.end() ? cached->storage : denoiser.device.newBuffer((__bridge id<MTLBuffer>)address);
            };
            const auto configured = std::ranges::fold_left(slots, std::expected<void, Failure>{}, [&](auto held, std::size_t slot) {
                return std::move(held).and_then([&] {
                    const auto& plane = planes[slot];
                    const auto change = [&] {
                        const auto update = [&] {
                            next.images[slot] = Binding{.plane = plane, .storage = import(slot, plane.buffer)};
                            return (next.images[slot].storage ? std::expected<void, Failure>{} : checked(denoiser.device)).transform([&] {
                                filter.setImage(names[slot], next.images[slot].storage, plane.format.rgb, extent.width, extent.height, plane.offset, 4U * plane.format.component, plane.row_bytes);
                            });
                        };
                        const auto remove = [&] {
                            filter.unsetImage(names[slot]);
                            return checked(denoiser.device);
                        };
                        return plane.buffer != nullptr ? update() : previous && previous->images[slot].plane.buffer == nullptr ? std::expected<void, Failure>{} : remove();
                    };
                    const auto reuse = [&] {
                        next.images[slot] = previous->images[slot];
                        return std::expected<void, Failure>{};
                    };
                    return previous && previous->extent == extent && previous->images[slot].plane == plane ? reuse() : change();
                });
            });
            return configured.and_then([&] { return checked(denoiser.device); })
                .and_then([&] {
                    apply(filter, spec, settings, previous);
                    return commit();
                })
                .transform([&] { lane.configured.emplace(std::move(next)); });
        };
        return checked(denoiser.device).and_then([&] { return unchanged ? commit() : bind(); }).and_then([&] {
            denoiser.pending = true;
            filter.executeAsync();
            return checked(denoiser.device).or_else([&](Failure failure) -> std::expected<void, Failure> {
                return synchronize(denoiser).and_then([&]() -> std::expected<void, Failure> { return std::unexpected{std::move(failure)}; });
            });
        });
    };
    const auto decode = [&](const metal_denoise_plane& plane) { return plane_of(plane, extent, denoiser.metal_device); };
    const auto image = decode(request.image);
    const auto& output = request.output;
    const std::array planes{image, output.buffer == nullptr && output.byte_offset == 0U && output.row_bytes == 0U ? image : decode(output), decode(request.albedo), decode(request.normal)};
    const auto usable = std::ranges::find_if_not(planes, [](const auto& plane) { return plane.has_value(); });
    return usable == planes.end() ? std::apply([&](const auto&... plane) { return submit({*plane...}); }, planes) : std::unexpected{usable->error()};
}

}

extern "C" uint64_t metal_denoiser_interface_digest() noexcept { return DENOISING_INTERFACE_DIGEST; }

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept {
    const std::unique_ptr<const metal_error> owned{error != &graphics::denoising::out_of_memory_error ? error : nullptr};
}

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        const auto create = [&] -> std::expected<void, Failure> {
            const auto queue = (__bridge id<MTLCommandQueue>)command_queue;
            const id<MTLDevice> metal_device = queue.device;
            oidn::getError();
            const auto open = [&] -> std::expected<void, Failure> {
                auto device = oidn::newMetalDevice(queue);
                return checked(device)
                    .and_then([&] {
                        device.commit();
                        return checked(device);
                    })
                    .transform([&] { *denoiser = std::make_unique<metal_denoiser>(metal_device, std::move(device)).release(); });
            };
            return !oidn::isMetalDeviceSupported(metal_device) ? std::unexpected{Failure{.status = metal_status_unsupported, .message = "Open Image Denoise does not support this Metal device"}}
                                                               : open();
        };
        return denoiser == nullptr                              ? invalid("missing denoiser output")
               : command_queue == nullptr                       ? invalid("missing Metal command queue")
               : interface_digest != DENOISING_INTERFACE_DIGEST ? invalid("denoiser interface mismatch")
                                                                : create();
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    const auto drained = graphics::denoising::contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? synchronize(*owned) : std::expected<void, Failure>{};
    });
    std::ranges::for_each(graphics::denoising::refusal(drained), [](const Failure& failure) static noexcept {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(failure.status), failure.message.c_str());
    });
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        const auto dispatch = [&] -> std::expected<void, Failure> {
            const auto spec = std::ranges::find(filters, request->kind, &Filter::kind);
            const auto run = [&](const Settings& settings) {
                const std::scoped_lock lock{denoiser->mutex};
                const auto index = static_cast<std::size_t>(spec - filters.begin());
                return execute(*denoiser, denoiser->lanes[index], *request, *spec, settings);
            };
            return spec == filters.end() ? invalid("unknown filter kind") : settings_of(*request, *spec).and_then(run);
        };
        return denoiser == nullptr ? invalid("missing denoiser") : request == nullptr ? invalid("missing denoise request") : dispatch();
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        const auto synchronized = [denoiser] {
            const std::scoped_lock lock{denoiser->mutex};
            return synchronize(*denoiser);
        };
        return denoiser == nullptr ? invalid("missing denoiser") : synchronized();
    }).error_or(metal_status_done);
}
