#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#include <OpenImageDenoise/oidn.hpp>
#include <os/log.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>

#include "graphics/denoising/errors.hpp"

namespace {

using graphics::denoising::Failure;

// --- [MODELS] --------------------------------------------------------------------------

struct Filter_shape {
    std::uint32_t width;
    std::uint32_t height;
    oidn::Format format;
    oidn::Quality quality;
    metal_denoise_flags flags;
    bool albedo;
    bool normal;
    bool inplace;

    auto operator==(const Filter_shape&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto invalid(std::string_view reason) -> std::unexpected<Failure> { return std::unexpected{Failure{.status = metal_status_invalid, .message = std::string{reason}}}; }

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
        std::unreachable();
    }();
    return status == metal_status_done ? std::expected<void, Failure>{}
                                            : std::unexpected{graphics::denoising::described_failure(status, message != nullptr && *message != '\0' ? message : "Open Image Denoise failed")};
}

auto log_failure(const std::expected<void, Failure>& result) noexcept -> void {
    if (!result) {
        const auto& failure = result.error();
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(failure.status), failure.message.c_str());
    }
}

auto shape_of(const metal_denoise_request& request) -> std::expected<Filter_shape, Failure> {
    constexpr std::array formats{oidn::Format::Float3, oidn::Format::Half3};
    constexpr std::array qualities{oidn::Quality::Fast, oidn::Quality::Balanced, oidn::Quality::High};
    const auto format = std::to_underlying(request.format);
    const auto quality = std::to_underlying(request.quality);
    const bool beauty = request.kind == metal_denoise_kind_beauty;
    const bool lightmap = request.kind == metal_denoise_kind_lightmap;
    const bool albedo = request.albedo_buffer != nullptr;
    const bool normal = request.normal_buffer != nullptr;
    const auto options = beauty ? std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_clean_aux : lightmap ? std::uint32_t{metal_denoise_flags_directional} : 0U;
    const auto reason = [&]() -> std::string_view {
        return request.reserved != 0U                                                  ? "reserved bits must be zero"
               : request.image_buffer == nullptr                                       ? "missing input image"
               : request.width == 0U || request.height == 0U                           ? "empty image"
               : format >= formats.size()                                              ? "unknown image format"
               : quality >= qualities.size()                                           ? "unknown filter quality"
               : request.kind > metal_denoise_kind_normal                         ? "unknown filter kind"
               : (request.flags & ~options) != 0U                                      ? "unsupported flags for filter"
               : !beauty && (albedo || normal)                                         ? "only beauty accepts guides"
               : !albedo && normal                                                     ? "normal guide requires albedo"
               : !albedo && (request.flags & metal_denoise_flags_clean_aux) != 0U ? "clean guides require albedo"
               : !std::isfinite(request.input_scale) || request.input_scale < 0.0F     ? "input scale must be finite and nonnegative"
               : !beauty && !lightmap && request.input_scale != 0.0F                   ? "auxiliary filters do not take an input scale"
                                                                                       : std::string_view{};
    }();
    const auto output = request.output_buffer;
    return !reason.empty() ? invalid(reason)
                           : std::expected<Filter_shape, Failure>{Filter_shape{
                                 .width = request.width,
                                 .height = request.height,
                                 .format = formats[format],
                                 .quality = qualities[quality],
                                 .flags = request.flags,
                                 .albedo = albedo,
                                 .normal = normal,
                                 .inplace = output == nullptr || output == request.image_buffer || output == request.albedo_buffer || output == request.normal_buffer
                             }};
}

}

// --- [SERVICES] ------------------------------------------------------------------------

struct metal_denoiser {
    struct Lane {
        oidn::FilterRef filter{};
        std::optional<Filter_shape> committed{};
        bool used{};
    };

    oidn::DeviceRef device;
    std::mutex mutex{};
    std::array<Lane, std::to_underlying(metal_denoise_kind_normal) + 1U> lanes{};
    std::expected<void, Failure> deferred{};
    bool pending{};

    explicit metal_denoiser(oidn::DeviceRef device_in)
        : device(std::move(device_in)) {}

    auto wait() -> std::expected<void, Failure> {
        device.sync();
        pending = false;
        return checked(device);
    }

    auto synchronize() -> std::expected<void, Failure> {
        auto completed = wait();
        std::ranges::for_each(lanes, [](Lane& lane) static {
            if (!std::exchange(lane.used, false)) {
                lane = {};
            }
        });
        return std::exchange(deferred, {}).and_then([&] { return std::move(completed); });
    }

    auto execute(const metal_denoise_request& request, const Filter_shape& shape) -> std::expected<void, Failure> {
        const std::array images{request.image_buffer, request.output_buffer != nullptr ? request.output_buffer : request.image_buffer, request.albedo_buffer, request.normal_buffer};
        const auto stride = shape.format == oidn::Format::Half3 ? sizeof(simd_half4) : sizeof(simd_float4);
        const auto channels = std::span{images}.first(request.kind == metal_denoise_kind_beauty ? images.size() : 2U);
        const auto slots = std::views::iota(std::size_t{}, channels.size());
        std::array<std::size_t, images.size()> sources{};
        std::ranges::transform(channels, sources.begin(), [&](void* _Nullable image) { return static_cast<std::size_t>(std::ranges::distance(channels.begin(), std::ranges::find(channels, image))); });
        auto distinct = slots | std::views::filter([&](std::size_t index) { return channels[index] != nullptr && sources[index] == index; });
        const auto fits = [&](std::size_t index) { return ((__bridge id<MTLBuffer>)channels[index]).length / stride / shape.height >= shape.width; };
        if (!std::ranges::all_of(distinct, fits)) {
            return invalid("Metal buffer is smaller than the requested four-channel image");
        }
        auto& lane = lanes[std::to_underlying(request.kind)];
        auto& filter = lane.filter;
        const bool changed = std::exchange(lane.committed, std::nullopt) != shape;
        if (changed && pending) {
            auto previous = wait();
            deferred = std::move(deferred).and_then([&] { return std::move(previous); });
        }
        if (!filter) {
            filter = device.newFilter(request.kind == metal_denoise_kind_lightmap ? "RTLightmap" : "RT");
        }
        const auto bind = [&]() -> std::expected<void, Failure> {
            const auto primary = request.kind == metal_denoise_kind_albedo ? "albedo" : request.kind == metal_denoise_kind_normal ? "normal" : "color";
            const std::array names{primary, "output", "albedo", "normal"};
            std::array<oidn::BufferRef, images.size()> buffers{};
            std::ranges::for_each(distinct, [&](std::size_t index) { buffers[index] = device.newBuffer((__bridge id<MTLBuffer>)channels[index]); });
            return checked(device).and_then([&] {
                std::ranges::for_each(slots, [&](std::size_t index) {
                    channels[index] != nullptr ? filter.setImage(names[index], buffers[sources[index]], shape.format, shape.width, shape.height, 0U, stride) : filter.unsetImage(names[index]);
                });
                return checked(device);
            });
        };
        const auto commit = [&] {
            if (changed) {
                filter.set("quality", shape.quality);
            }
            if (changed && request.kind == metal_denoise_kind_beauty) {
                const bool srgb = (shape.flags & metal_denoise_flags_ldr_srgb) != 0U;
                filter.set("hdr", !srgb);
                filter.set("srgb", srgb);
                filter.set("cleanAux", (shape.flags & metal_denoise_flags_clean_aux) != 0U);
            }
            if (changed && request.kind == metal_denoise_kind_lightmap) {
                filter.set("directional", (shape.flags & metal_denoise_flags_directional) != 0U);
            }
            filter.set("inputScale", request.input_scale > 0.0F ? request.input_scale : std::numeric_limits<float>::quiet_NaN());
            filter.commit();
            return checked(device);
        };
        const auto submit = [&] {
            lane.committed = shape;
            lane.used = true;
            pending = true;
            filter.executeAsync();
            return checked(device).or_else([&](Failure failure) -> std::expected<void, Failure> {
                log_failure(wait());
                return std::unexpected{std::move(failure)};
            });
        };
        return checked(device).and_then(bind).and_then(commit).and_then(submit);
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" uint64_t metal_denoiser_interface_digest() noexcept { return DENOISING_INTERFACE_DIGEST; }

extern "C" const char* metal_error_message_read(const metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void metal_error_destroy(const metal_error* _Nullable error) noexcept {
    const std::unique_ptr<const metal_error> owned{error != &graphics::denoising::out_of_memory_error ? error : nullptr};
}

extern "C" metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, [&] -> std::expected<void, Failure> {
        std::ranges::fill(graphics::denoising::borrowed(denoiser), nullptr);
        const auto create = [&]() -> std::expected<void, Failure> {
            const auto queue = (__bridge id<MTLCommandQueue>)command_queue;
            oidn::getError();
            if (!oidn::isMetalDeviceSupported(queue.device)) {
                return std::unexpected{Failure{.status = metal_status_unsupported, .message = "Open Image Denoise does not support this Metal device"}};
            }
            auto device = oidn::newMetalDevice(queue);
            return checked(device)
                .and_then([&] {
                    device.commit();
                    return checked(device);
                })
                .transform([&] { *denoiser = std::make_unique<metal_denoiser>(std::move(device)).release(); });
        };
        return denoiser == nullptr                                   ? invalid("missing denoiser output")
               : command_queue == nullptr                            ? invalid("missing Metal command queue")
               : interface_digest != DENOISING_INTERFACE_DIGEST ? invalid("denoiser interface mismatch")
                                                                     : create();
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    log_failure(graphics::denoising::contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? owned->synchronize() : std::expected<void, Failure>{};
    }));
}

extern "C" metal_status metal_denoiser_execute(
    metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, [&] -> std::expected<void, Failure> {
        return denoiser == nullptr  ? invalid("missing denoiser")
               : request == nullptr ? invalid("missing denoise request")
                                    : shape_of(*request).and_then([&](const Filter_shape& shape) {
                                          const std::scoped_lock lock{denoiser->mutex};
                                          return denoiser->execute(*request, shape);
                                      });
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, [&] -> std::expected<void, Failure> {
        const auto synchronized = [denoiser] {
            const std::scoped_lock lock{denoiser->mutex};
            return denoiser->synchronize();
        };
        return denoiser == nullptr ? invalid("missing denoiser") : synchronized();
    }).error_or(metal_status_done);
}
