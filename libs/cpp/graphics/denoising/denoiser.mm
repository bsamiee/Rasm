#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <OpenImageDenoise/oidn.hpp>
#include <os/log.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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
#include <variant>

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

struct Kind_spec {
    const char* filter_name;
    const char* primary_image;
    std::uint32_t allowed_flags;
    bool guides;
    bool scales;
};

struct Filter_setting {
    const char* name;
    std::variant<bool, float, oidn::Quality> value;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::uint8_t {
    missing_output,
    missing_queue,
    interface_mismatch,
    missing_denoiser,
    missing_request,
    nonzero_reserved,
    missing_image,
    empty_image,
    unknown_format,
    unknown_quality,
    unknown_kind,
    unsupported_flags,
    guides_outside_beauty,
    normal_requires_albedo,
    clean_aux_requires_albedo,
    invalid_input_scale,
    auxiliary_input_scale,
    buffer_wrong_device,
    buffer_too_small
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct metal_denoiser {
    struct Lane {
        oidn::FilterRef filter{};
        std::optional<Filter_shape> committed{};
        bool used{};
        bool pending{};
    };

    id<MTLDevice> metal_device;
    oidn::DeviceRef device;
    std::mutex mutex{};
    std::expected<void, Failure> deferred{};
    Lane beauty{};
    Lane lightmap{};
    Lane albedo{};
    Lane normal{};

    explicit metal_denoiser(id<MTLDevice> metal_device_in, oidn::DeviceRef device_in)
        : metal_device(metal_device_in), device(std::move(device_in)) {}

    auto lanes() noexcept -> std::array<std::reference_wrapper<Lane>, 4> { return {std::ref(beauty), std::ref(lightmap), std::ref(albedo), std::ref(normal)}; }

    auto lane_for(metal_denoise_kind kind) noexcept -> Lane& {
        switch (kind) {
        case metal_denoise_kind_beauty:
            return beauty;
        case metal_denoise_kind_lightmap:
            return lightmap;
        case metal_denoise_kind_albedo:
            return albedo;
        case metal_denoise_kind_normal:
            return normal;
        }
        std::unreachable();
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto describe(Refusal refusal) noexcept -> std::string_view {
    switch (refusal) {
    case Refusal::missing_output:
        return "missing denoiser output";
    case Refusal::missing_queue:
        return "missing Metal command queue";
    case Refusal::interface_mismatch:
        return "denoiser interface mismatch";
    case Refusal::missing_denoiser:
        return "missing denoiser";
    case Refusal::missing_request:
        return "missing denoise request";
    case Refusal::nonzero_reserved:
        return "reserved bits must be zero";
    case Refusal::missing_image:
        return "missing input image";
    case Refusal::empty_image:
        return "empty image";
    case Refusal::unknown_format:
        return "unknown image format";
    case Refusal::unknown_quality:
        return "unknown filter quality";
    case Refusal::unknown_kind:
        return "unknown filter kind";
    case Refusal::unsupported_flags:
        return "unsupported flags for filter";
    case Refusal::guides_outside_beauty:
        return "only beauty accepts guides";
    case Refusal::normal_requires_albedo:
        return "normal guide requires albedo";
    case Refusal::clean_aux_requires_albedo:
        return "clean guides require albedo";
    case Refusal::invalid_input_scale:
        return "input scale must be finite and nonnegative";
    case Refusal::auxiliary_input_scale:
        return "auxiliary filters do not take an input scale";
    case Refusal::buffer_wrong_device:
        return "Metal buffer belongs to a different device";
    case Refusal::buffer_too_small:
        return "Metal buffer is smaller than the requested four-channel image";
    }
    std::unreachable();
}

auto invalid(Refusal refusal) -> std::unexpected<Failure> { return std::unexpected{Failure{.status = metal_status_invalid, .message = std::string{describe(refusal)}}}; }

auto checked(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    const auto status = [error] noexcept {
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
                                       : std::unexpected{Failure{.status = status, .message = std::string{message != nullptr && *message != '\0' ? message : "Open Image Denoise failed"}}};
}

auto failure_of(const std::expected<void, Failure>& result [[clang::lifetimebound]]) noexcept -> std::optional<const Failure&> {
    return result ? std::nullopt : std::optional<const Failure&>{result.error()};
}

auto log_failure(const std::expected<void, Failure>& result) noexcept -> void {
    std::ranges::for_each(failure_of(result), [](const Failure& failure) static noexcept {
        os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(failure.status), failure.message.c_str());
    });
}

constexpr auto format_of(metal_pixel_format format) noexcept -> std::optional<oidn::Format> {
    switch (format) {
    case metal_pixel_format_float4:
        return oidn::Format::Float3;
    case metal_pixel_format_half4:
        return oidn::Format::Half3;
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

constexpr auto spec_of(metal_denoise_kind kind) noexcept -> std::optional<Kind_spec> {
    switch (kind) {
    case metal_denoise_kind_beauty:
        return Kind_spec{.filter_name = "RT", .primary_image = "color", .allowed_flags = std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_clean_aux, .guides = true, .scales = true};
    case metal_denoise_kind_lightmap:
        return Kind_spec{.filter_name = "RTLightmap", .primary_image = "color", .allowed_flags = std::uint32_t{metal_denoise_flags_directional}, .guides = false, .scales = true};
    case metal_denoise_kind_albedo:
        return Kind_spec{.filter_name = "RT", .primary_image = "albedo", .allowed_flags = 0U, .guides = false, .scales = false};
    case metal_denoise_kind_normal:
        return Kind_spec{.filter_name = "RT", .primary_image = "normal", .allowed_flags = 0U, .guides = false, .scales = false};
    }
    return std::nullopt;
}

auto shape_of(const metal_denoise_request& request, const Kind_spec& spec) -> std::expected<Filter_shape, Failure> {
    const bool albedo = request.albedo_buffer != nullptr;
    const bool normal = request.normal_buffer != nullptr;
    const auto format = format_of(request.format);
    const auto quality = quality_of(request.quality);
    const auto build = [&](oidn::Format decoded_format, oidn::Quality decoded_quality) -> std::expected<Filter_shape, Failure> {
        const void* const output = request.output_buffer;
        return (request.flags & ~spec.allowed_flags) != 0U                         ? invalid(Refusal::unsupported_flags)
               : !spec.guides && (albedo || normal)                                ? invalid(Refusal::guides_outside_beauty)
               : !albedo && normal                                                 ? invalid(Refusal::normal_requires_albedo)
               : !albedo && (request.flags & metal_denoise_flags_clean_aux) != 0U  ? invalid(Refusal::clean_aux_requires_albedo)
               : !std::isfinite(request.input_scale) || request.input_scale < 0.0F ? invalid(Refusal::invalid_input_scale)
               : !spec.scales && request.input_scale != 0.0F ? invalid(Refusal::auxiliary_input_scale)
                                                             : std::expected<Filter_shape, Failure>{Filter_shape{
                                                                   .width = request.width,
                                                                   .height = request.height,
                                                                   .format = decoded_format,
                                                                   .quality = decoded_quality,
                                                                   .flags = request.flags,
                                                                   .albedo = albedo,
                                                                   .normal = normal,
                                                                   .inplace = output == nullptr || output == request.image_buffer || output == request.albedo_buffer || output == request.normal_buffer
                                                               }};
    };
    return request.reserved != 0U                        ? invalid(Refusal::nonzero_reserved)
           : request.image_buffer == nullptr             ? invalid(Refusal::missing_image)
           : request.width == 0U || request.height == 0U ? invalid(Refusal::empty_image)
           : !format                                     ? invalid(Refusal::unknown_format)
           : !quality                                    ? invalid(Refusal::unknown_quality)
                                                         : build(*format, *quality);
}

auto settings_for(metal_denoise_kind kind, const Filter_shape& shape, float input_scale, bool changed) noexcept -> std::array<std::optional<Filter_setting>, 5> {
    const auto quality = changed ? std::optional{Filter_setting{.name = "quality", .value = shape.quality}} : std::nullopt;
    const auto scale = Filter_setting{.name = "inputScale", .value = input_scale > 0.0F ? input_scale : std::numeric_limits<float>::quiet_NaN()};
    switch (kind) {
    case metal_denoise_kind_beauty: {
        const bool srgb = (shape.flags & metal_denoise_flags_ldr_srgb) != 0U;
        return {
            quality,
            changed ? std::optional{Filter_setting{.name = "hdr", .value = !srgb}} : std::nullopt,
            changed ? std::optional{Filter_setting{.name = "srgb", .value = srgb}} : std::nullopt,
            changed ? std::optional{Filter_setting{.name = "cleanAux", .value = (shape.flags & metal_denoise_flags_clean_aux) != 0U}} : std::nullopt,
            scale
        };
    }
    case metal_denoise_kind_lightmap:
        return {
            quality, changed ? std::optional{Filter_setting{.name = "directional", .value = (shape.flags & metal_denoise_flags_directional) != 0U}} : std::nullopt, scale, std::nullopt, std::nullopt
        };
    case metal_denoise_kind_albedo:
    case metal_denoise_kind_normal:
        return {quality, std::nullopt, std::nullopt, std::nullopt, std::nullopt};
    }
    std::unreachable();
}

auto wait(metal_denoiser& denoiser) -> std::expected<void, Failure> {
    denoiser.device.sync();
    std::ranges::for_each(denoiser.lanes(), [](metal_denoiser::Lane& lane) static noexcept { lane.pending = false; });
    return checked(denoiser.device);
}

auto synchronize(metal_denoiser& denoiser) -> std::expected<void, Failure> {
    auto completed = wait(denoiser);
    const auto all = denoiser.lanes();
    std::ranges::for_each(all | std::views::filter([](const metal_denoiser::Lane& lane) static noexcept { return !lane.used; }), [](metal_denoiser::Lane& lane) static { lane = {}; });
    std::ranges::for_each(all, [](metal_denoiser::Lane& lane) static noexcept { lane.used = false; });
    return std::exchange(denoiser.deferred, {}).and_then([&] { return std::move(completed); });
}

auto execute(metal_denoiser& denoiser, const metal_denoise_request& request, const Kind_spec& spec, const Filter_shape& shape) -> std::expected<void, Failure> {
    const std::array images{request.image_buffer, request.output_buffer != nullptr ? request.output_buffer : request.image_buffer, request.albedo_buffer, request.normal_buffer};
    const auto stride = shape.format == oidn::Format::Half3 ? sizeof(simd_half4) : sizeof(simd_float4);
    const auto channels = std::span{images}.first(spec.guides ? images.size() : 2U);
    const auto slots = std::views::indices(channels.size());
    std::array<std::size_t, images.size()> sources{};
    std::ranges::transform(channels, sources.begin(), [&](void* _Nullable image) { return static_cast<std::size_t>(std::ranges::distance(channels.begin(), std::ranges::find(channels, image))); });
    auto distinct = slots | std::views::filter([&](std::size_t index) { return channels[index] != nullptr && sources[index] == index; });
    const auto same_device = [&](std::size_t index) { return [((__bridge id<MTLBuffer>)channels[index]).device isEqual:denoiser.metal_device]; };
    const auto fits = [&](std::size_t index) { return ((__bridge id<MTLBuffer>)channels[index]).length / stride / shape.height >= shape.width; };
    const auto validated = [&] -> std::expected<void, Failure> {
        return !std::ranges::all_of(distinct, same_device) ? invalid(Refusal::buffer_wrong_device)
               : !std::ranges::all_of(distinct, fits)      ? invalid(Refusal::buffer_too_small)
                                                           : checked(denoiser.device);
    };
    const auto run = [&] -> std::expected<void, Failure> {
        auto& lane = denoiser.lane_for(request.kind);
        const bool changed = std::exchange(lane.committed, std::nullopt) != shape;
        auto previous = changed && lane.pending ? wait(denoiser) : std::expected<void, Failure>{};
        denoiser.deferred = std::move(denoiser.deferred).and_then([&] { return std::move(previous); });
        const auto open_filter = [&] -> oidn::FilterRef& {
            lane.filter = denoiser.device.newFilter(spec.filter_name);
            return lane.filter;
        };
        oidn::FilterRef& filter = lane.filter ? lane.filter : open_filter();
        const auto bind = [&] -> std::expected<void, Failure> {
            const std::array names{spec.primary_image, "output", "albedo", "normal"};
            std::array<oidn::BufferRef, images.size()> buffers{};
            std::ranges::for_each(distinct, [&](std::size_t index) { buffers[index] = denoiser.device.newBuffer((__bridge id<MTLBuffer>)channels[index]); });
            return checked(denoiser.device).and_then([&] {
                std::ranges::for_each(slots, [&](std::size_t index) {
                    channels[index] != nullptr ? filter.setImage(names[index], buffers[sources[index]], shape.format, shape.width, shape.height, 0U, stride) : filter.unsetImage(names[index]);
                });
                return checked(denoiser.device);
            });
        };
        const auto commit = [&] -> std::expected<void, Failure> {
            const auto settings = settings_for(request.kind, shape, request.input_scale, changed);
            std::ranges::for_each(settings | std::views::join, [&](const Filter_setting& setting) { setting.value.visit([&](const auto value) { filter.set(setting.name, value); }); });
            filter.commit();
            return checked(denoiser.device);
        };
        const auto submit = [&] -> std::expected<void, Failure> {
            lane.committed = shape;
            lane.used = true;
            lane.pending = true;
            filter.executeAsync();
            return checked(denoiser.device).or_else([&](Failure failure) -> std::expected<void, Failure> {
                log_failure(wait(denoiser));
                return std::unexpected{std::move(failure)};
            });
        };
        return checked(denoiser.device).and_then(bind).and_then(commit).and_then(submit);
    };
    return validated().and_then(run);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            const id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)command_queue;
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
        return denoiser == nullptr                              ? invalid(Refusal::missing_output)
               : command_queue == nullptr                       ? invalid(Refusal::missing_queue)
               : interface_digest != DENOISING_INTERFACE_DIGEST ? invalid(Refusal::interface_mismatch)
                                                                : create();
    }).error_or(metal_status_done);
}

extern "C" void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser) noexcept {
    log_failure(graphics::denoising::contain([denoiser] {
        const std::unique_ptr<metal_denoiser> owned{denoiser};
        return owned ? synchronize(*owned) : std::expected<void, Failure>{};
    }));
}

extern "C" metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        const auto dispatch = [&] -> std::expected<void, Failure> {
            const auto spec = spec_of(request->kind);
            const auto run_with = [&](const Kind_spec& resolved) {
                return shape_of(*request, resolved).and_then([&](const Filter_shape& shape) {
                    const std::scoped_lock lock{denoiser->mutex};
                    return execute(*denoiser, *request, resolved, shape);
                });
            };
            return !spec ? invalid(Refusal::unknown_kind) : run_with(*spec);
        };
        return denoiser == nullptr ? invalid(Refusal::missing_denoiser) : request == nullptr ? invalid(Refusal::missing_request) : dispatch();
    }).error_or(metal_status_done);
}

extern "C" metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(graphics::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        const auto synchronized = [denoiser] {
            const std::scoped_lock lock{denoiser->mutex};
            return synchronize(*denoiser);
        };
        return denoiser == nullptr ? invalid(Refusal::missing_denoiser) : synchronized();
    }).error_or(metal_status_done);
}
