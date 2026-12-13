#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#include <OpenImageDenoise/oidn.hpp>
#include <os/log.h>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>

#include "graphics/denoising/error.hpp"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pixel_layout {
    rasm_metal_pixel_format key;
    oidn::Format format;
    std::size_t stride;
};

struct Status_entry {
    oidn::Error error;
    rasm_metal_status status;
};

struct Quality_entry {
    rasm_metal_denoise_quality key;
    oidn::Quality value;
};

struct Filter_plan {
    const char* _Nonnull type;
    const char* _Nonnull primary;
    std::array<std::optional<const char* _Nonnull>, 2> enabled{};
};

struct Denoise_images {
    id<MTLBuffer> _Nonnull image;
    id<MTLBuffer> _Nonnull output;
    id<MTLBuffer> _Nullable albedo;
    id<MTLBuffer> _Nullable normal;
};

struct Denoise_request {
    Denoise_images images;
    Pixel_layout layout;
    std::uint32_t width;
    std::uint32_t height;
    std::optional<float> input_scale;
    oidn::Quality quality;
    Filter_plan filter;
};

using rasm::denoising::Failure;

}

// --- [SERVICES] ------------------------------------------------------------------------

struct rasm_metal_denoiser {
    oidn::DeviceRef device;
    std::mutex mutex{};
    std::optional<oidn::FilterRef> submitted{};
    std::optional<Failure> deferred_failure{};

    explicit rasm_metal_denoiser(oidn::DeviceRef device_in)
        : device(std::move(device_in)) {}
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr std::array status_table{
    Status_entry{.error = oidn::Error::None, .status = rasm_metal_status_done},
    Status_entry{.error = oidn::Error::OutOfMemory, .status = rasm_metal_status_out_of_memory},
    Status_entry{.error = oidn::Error::InvalidArgument, .status = rasm_metal_status_invalid},
    Status_entry{.error = oidn::Error::InvalidOperation, .status = rasm_metal_status_invalid},
    Status_entry{.error = oidn::Error::UnsupportedHardware, .status = rasm_metal_status_unsupported},
};

constexpr std::array quality_table{
    Quality_entry{.key = rasm_metal_denoise_quality_fast, .value = oidn::Quality::Fast},
    Quality_entry{.key = rasm_metal_denoise_quality_balanced, .value = oidn::Quality::Balanced},
    Quality_entry{.key = rasm_metal_denoise_quality_high, .value = oidn::Quality::High},
};

constexpr std::array pixel_layout_table{
    Pixel_layout{.key = rasm_metal_pixel_format_float4, .format = oidn::Format::Float3, .stride = 4U * sizeof(float)},
    Pixel_layout{.key = rasm_metal_pixel_format_half4, .format = oidn::Format::Half3, .stride = 4U * sizeof(std::uint16_t)},
};

constexpr auto has_flag(rasm_metal_denoise_flags flags, rasm_metal_denoise_flags bit) noexcept -> bool { return (flags & bit) != 0U; }

constexpr auto status_of(oidn::Error error) noexcept -> rasm_metal_status {
    const auto found = std::ranges::find(status_table, error, &Status_entry::error);
    return found != status_table.end() ? found->status : rasm_metal_status_failed;
}

constexpr auto quality_of(rasm_metal_denoise_quality quality) noexcept -> std::optional<oidn::Quality> {
    const auto found = std::ranges::find(quality_table, quality, &Quality_entry::key);
    return found != quality_table.end() ? std::optional{found->value} : std::nullopt;
}

constexpr auto pixel_layout_of(rasm_metal_pixel_format format) noexcept -> std::optional<Pixel_layout> {
    const auto found = std::ranges::find(pixel_layout_table, format, &Pixel_layout::key);
    return found != pixel_layout_table.end() ? std::optional{*found} : std::nullopt;
}

auto check_device(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    return error == oidn::Error::None ? std::expected<void, Failure>{} : std::unexpected{rasm::denoising::described_failure(status_of(error), message != nullptr ? message : "")};
}

auto checked_total_bytes(std::uint32_t width, std::uint32_t height, std::size_t pixel_stride) noexcept -> std::expected<std::size_t, Failure> {
    std::size_t row_bytes = 0U;
    std::size_t total_bytes = 0U;
    return width != 0U && height != 0U && !ckd_mul(&row_bytes, std::size_t{width}, pixel_stride) && !ckd_mul(&total_bytes, row_bytes, std::size_t{height})
               ? std::expected<std::size_t, Failure>{total_bytes}
               : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

auto decode_filter(const rasm_metal_denoise_request& request) noexcept -> std::optional<Filter_plan> {
    const bool albedo = request.albedo_buffer != nullptr;
    const bool normal = request.normal_buffer != nullptr;
    switch (request.kind) {
    case rasm_metal_denoise_kind_beauty: {
        constexpr auto flags = rasm_metal_denoise_flags_clean_aux | rasm_metal_denoise_flags_ldr_srgb;
        const bool clean_aux = has_flag(request.flags, rasm_metal_denoise_flags_clean_aux);
        const bool srgb = has_flag(request.flags, rasm_metal_denoise_flags_ldr_srgb);
        return (request.flags & ~flags) == 0U && (albedo || (!normal && !clean_aux))
                   ? std::optional{Filter_plan{.type = "RT", .primary = "color", .enabled = {srgb ? "srgb" : "hdr", clean_aux ? std::optional{"cleanAux"} : std::nullopt}}}
                   : std::nullopt;
    }
    case rasm_metal_denoise_kind_lightmap: {
        const bool directional = has_flag(request.flags, rasm_metal_denoise_flags_directional);
        return (request.flags & ~rasm_metal_denoise_flags_directional) == 0U && !albedo && !normal
                   ? std::optional{Filter_plan{.type = "RTLightmap", .primary = "color", .enabled = {directional ? std::optional{"directional"} : std::nullopt}}}
                   : std::nullopt;
    }
    case rasm_metal_denoise_kind_albedo:
    case rasm_metal_denoise_kind_normal:
        return request.flags == rasm_metal_denoise_flags_none && !albedo && !normal && request.input_scale == 0.0F
                   ? std::optional{Filter_plan{.type = "RT", .primary = request.kind == rasm_metal_denoise_kind_albedo ? "albedo" : "normal"}}
                   : std::nullopt;
    }
    return std::nullopt;
}

auto decode_images(const rasm_metal_denoise_request& request, std::size_t bytes) -> std::expected<Denoise_images, Failure> {
    const auto image = (__bridge id<MTLBuffer>)request.image_buffer;
    const auto output = request.output_buffer != nullptr ? (__bridge id<MTLBuffer>)request.output_buffer : image;
    const auto albedo = (__bridge id<MTLBuffer>)request.albedo_buffer;
    const auto normal = (__bridge id<MTLBuffer>)request.normal_buffer;
    const auto fits = [bytes](id<MTLBuffer> _Nullable buffer) { return buffer == nil || buffer.length >= bytes; };
    const bool valid = image != nil && fits(image) && (output == image || fits(output)) && fits(albedo) && fits(normal);
    return valid ? std::expected<Denoise_images, Failure>{Denoise_images{
                       .image = static_cast<id<MTLBuffer> _Nonnull>(image),
                       .output = static_cast<id<MTLBuffer> _Nonnull>(output),
                       .albedo = albedo,
                       .normal = normal,
                   }}
                 : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

auto decode_request(const rasm_metal_denoise_request& request) -> std::expected<Denoise_request, Failure> {
    const auto layout = pixel_layout_of(request.format);
    const auto quality = quality_of(request.quality);
    const auto filter = decode_filter(request);
    const bool valid = layout && quality && filter && request.reserved == 0U && std::isfinite(request.input_scale) && request.input_scale >= 0.0F;
    const auto required_bytes = valid ? checked_total_bytes(request.width, request.height, layout->stride) : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
    return required_bytes.and_then([&](std::size_t bytes) { return decode_images(request, bytes); }).transform([&](Denoise_images images) {
        return Denoise_request{
            .images = std::move(images),
            .layout = *layout,
            .width = request.width,
            .height = request.height,
            .input_scale = request.input_scale > 0.0F ? std::optional{request.input_scale} : std::nullopt,
            .quality = *quality,
            .filter = *filter,
        };
    });
}

auto map_buffer(oidn::DeviceRef& device, id<MTLBuffer> _Nonnull buffer) -> std::expected<oidn::BufferRef, Failure> {
    oidn::BufferRef mapped = device.newBuffer(buffer);
    return mapped ? std::expected<oidn::BufferRef, Failure>{std::move(mapped)} : std::unexpected{check_device(device).error_or(Failure{.status = rasm_metal_status_failed})};
}

auto bind_images(oidn::DeviceRef& device, oidn::FilterRef& filter, const Denoise_request& request) -> std::expected<void, Failure> {
    const auto& images = request.images;
    const auto bind = [&](const char* _Nonnull channel, const oidn::BufferRef& buffer) {
        filter.setImage(channel, buffer, request.layout.format, request.width, request.height, 0U, request.layout.stride);
    };
    const auto bind_guide = [&](const char* _Nonnull channel, id<MTLBuffer> _Nullable buffer) -> std::expected<void, Failure> {
        return buffer != nil ? map_buffer(device, static_cast<id<MTLBuffer> _Nonnull>(buffer)).transform([&](const oidn::BufferRef& mapped) { bind(channel, mapped); })
                             : std::expected<void, Failure>{};
    };
    const auto output = map_buffer(device, images.image).and_then([&](oidn::BufferRef primary) {
        bind(request.filter.primary, primary);
        return images.output == images.image ? std::expected<oidn::BufferRef, Failure>{std::move(primary)} : map_buffer(device, images.output);
    });
    return output.transform([&](const oidn::BufferRef& mapped) { bind("output", mapped); }).and_then([&] { return bind_guide("albedo", images.albedo); }).and_then([&] {
        return bind_guide("normal", images.normal);
    });
}

auto wait_for_filter(rasm_metal_denoiser& denoiser) -> std::expected<void, Failure> {
    denoiser.device.sync();
    denoiser.submitted.reset();
    return check_device(denoiser.device);
}

auto build_filter(rasm_metal_denoiser& denoiser, const Denoise_request& request) -> std::expected<oidn::FilterRef, Failure> {
    auto& device = denoiser.device;
    auto filter = device.newFilter(request.filter.type);
    const auto bound = filter ? bind_images(device, filter, request) : std::unexpected{check_device(device).error_or(Failure{.status = rasm_metal_status_failed})};
    return bound
        .and_then([&] {
            std::ranges::for_each(request.filter.enabled | std::views::join, [&](const char* name) { filter.set(name, true); });
            std::ranges::for_each(request.input_scale, [&](float scale) { filter.set("inputScale", scale); });
            filter.set("quality", request.quality);
            return check_device(device);
        })
        .and_then([&] {
            // A new OIDN filter waits for earlier work during its first commit.
            // Retire that work here so sync reports its error independently of this request.
            auto previous = denoiser.submitted ? wait_for_filter(denoiser) : std::expected<void, Failure>{};
            denoiser.deferred_failure = std::move(denoiser.deferred_failure).or_else([&]() -> std::optional<Failure> {
                return previous ? std::nullopt : std::optional{std::move(previous).error()};
            });
            filter.commit();
            return check_device(device);
        })
        .transform([&] { return std::move(filter); });
}

auto make_denoiser(id<MTLCommandQueue> queue) -> std::expected<std::unique_ptr<rasm_metal_denoiser>, Failure> {
    oidn::getError();
    oidn::DeviceRef device = oidn::newMetalDevice(queue);
    return device ? [&] {
        device.commit();
        return check_device(device).transform([&] { return std::make_unique<rasm_metal_denoiser>(std::move(device)); });
    }()
                  : std::unexpected{check_device(device).error_or(Failure{.status = rasm_metal_status_failed})};
}

auto synchronize(rasm_metal_denoiser& denoiser) -> std::expected<void, Failure> {
    auto current = wait_for_filter(denoiser);
    auto previous = std::exchange(denoiser.deferred_failure, std::nullopt);
    return previous ? std::unexpected{std::move(*previous)} : std::move(current);
}

auto log_synchronization_failure(const Failure& failure) noexcept -> void {
    os_log_error(OS_LOG_DEFAULT, "Unable to synchronize the native denoiser (%u): %{public}s", std::to_underlying(failure.status), failure.message.c_str());
}

auto submit_filter(rasm_metal_denoiser& denoiser, oidn::FilterRef filter) -> std::expected<void, Failure> {
    denoiser.submitted.emplace(std::move(filter)).executeAsync();
    return check_device(denoiser.device).or_else([&](Failure failure) -> std::expected<void, Failure> {
        const auto synchronized = wait_for_filter(denoiser);
        const auto cleanup_failure = synchronized ? std::nullopt : std::optional<const Failure&>{synchronized.error()};
        std::ranges::for_each(cleanup_failure, log_synchronization_failure);
        return std::unexpected{std::move(failure)};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" const char* rasm_metal_error_message_read(const rasm_metal_error* _Nullable error) noexcept { return error != nullptr ? error->message : ""; }

extern "C" void rasm_metal_error_destroy(rasm_metal_error* _Nullable error) noexcept { const std::unique_ptr<rasm::denoising::Owned_error> owned{error != nullptr ? error->owner : nullptr}; }

extern "C" rasm_metal_status rasm_metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, rasm_metal_denoiser* _Nullable* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        std::ranges::fill(rasm::denoising::borrowed(denoiser), nullptr);
        return denoiser == nullptr || command_queue == nullptr || interface_digest != RASM_DENOISING_INTERFACE_DIGEST
                   ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
                   : make_denoiser((__bridge id<MTLCommandQueue>)command_queue).transform([&](auto device) { *denoiser = device.release(); });
    });
}

extern "C" void rasm_metal_denoiser_destroy(rasm_metal_denoiser* _Nullable denoiser) noexcept {
    const auto released = rasm::denoising::contain([denoiser] {
        const std::unique_ptr<rasm_metal_denoiser> owned{denoiser};
        return owned ? synchronize(*owned) : std::expected<void, Failure>{};
    });
    const auto failure = released ? std::nullopt : std::optional<const Failure&>{released.error()};
    std::ranges::for_each(failure, log_synchronization_failure);
}

extern "C" rasm_metal_status rasm_metal_denoiser_execute(
    rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_denoise_request* _Nullable request, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        return denoiser == nullptr || request == nullptr ? std::unexpected{Failure{.status = rasm_metal_status_invalid}} : decode_request(*request).and_then([&](const Denoise_request& job) {
            const std::scoped_lock lock{denoiser->mutex};
            return build_filter(*denoiser, job).and_then([&](oidn::FilterRef filter) { return submit_filter(*denoiser, std::move(filter)); });
        });
    });
}

extern "C" rasm_metal_status rasm_metal_denoiser_sync(rasm_metal_denoiser* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        return denoiser == nullptr ? std::unexpected{Failure{.status = rasm_metal_status_invalid}} : [&] {
            const std::scoped_lock lock{denoiser->mutex};
            return synchronize(*denoiser);
        }();
    });
}
