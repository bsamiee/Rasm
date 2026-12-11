#if !__has_feature(objc_arc)
#error "libs/cpp/graphics/denoising/denoiser.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#include "graphics/denoising/denoiser.h"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#include <OpenImageDenoise/oidn.hpp>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "graphics/denoising/error.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Auxiliary_channel : std::uint8_t {
    albedo,
    normal,
};

enum class Oidn_filter : std::uint8_t {
    rt,
    rt_lightmap,
};

enum class Oidn_channel : std::uint8_t {
    color,
    albedo,
    normal,
    output,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<const char* _Nonnull, 2> filter_names{"RT", "RTLightmap"};
constexpr std::array<const char* _Nonnull, 4> channel_names{"color", "albedo", "normal", "output"};

// --- [MODELS] --------------------------------------------------------------------------

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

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

struct Beauty_mode {
    id<MTLBuffer> _Nullable albedo;
    id<MTLBuffer> _Nullable normal;
    bool clean_aux;
    bool ldr_srgb;
};

struct Lightmap_mode {
    bool directional;
};

struct Auxiliary_mode {
    Auxiliary_channel channel;
};

using Denoise_mode = std::variant<Beauty_mode, Lightmap_mode, Auxiliary_mode>;

struct Denoise_buffers {
    id<MTLBuffer> _Nullable image;
    id<MTLBuffer> _Nullable output;
    id<MTLBuffer> _Nullable albedo;
    id<MTLBuffer> _Nullable normal;
};

struct Denoise_request {
    id<MTLBuffer> _Nonnull image;
    id<MTLBuffer> _Nonnull output;
    Pixel_layout layout;
    std::uint32_t width;
    std::uint32_t height;
    float input_scale;
    oidn::Quality quality;
    Denoise_mode mode;
};

using rasm::denoising::Failure;

using Mode_decoder = auto (*)(const rasm_metal_denoise_request&, const Denoise_buffers&) -> std::expected<Denoise_mode, Failure>;

struct Kind_entry {
    Mode_decoder decode;
    rasm_metal_denoise_kind kind;
    std::uint32_t allowed_flags;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct rasm_metal_denoiser {
    oidn::DeviceRef device;
    std::mutex mutex{};
    std::vector<oidn::FilterRef> submitted{};

    explicit rasm_metal_denoiser(oidn::DeviceRef device_in)
        : device(std::move(device_in)) {
        submitted.reserve(4U);
    }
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

constexpr auto quality_of(rasm_metal_denoise_quality quality) noexcept -> std::expected<oidn::Quality, Failure> {
    const auto found = std::ranges::find(quality_table, quality, &Quality_entry::key);
    return found != quality_table.end() ? std::expected<oidn::Quality, Failure>{found->value} : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

constexpr auto pixel_layout_of(rasm_metal_pixel_format format) noexcept -> std::expected<Pixel_layout, Failure> {
    const auto found = std::ranges::find(pixel_layout_table, format, &Pixel_layout::key);
    return found != pixel_layout_table.end() ? std::expected<Pixel_layout, Failure>{*found} : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

constexpr std::array kind_table{
    Kind_entry{
        .decode = [](const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) static -> std::expected<Denoise_mode, Failure> {
            const bool clean_aux = has_flag(request.flags, rasm_metal_denoise_flags_clean_aux);
            const bool ldr_srgb = has_flag(request.flags, rasm_metal_denoise_flags_ldr_srgb);
            return (buffers.normal != nil && buffers.albedo == nil) || (clean_aux && buffers.albedo == nil && buffers.normal == nil)
                       ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
                       : std::expected<Denoise_mode, Failure>{Beauty_mode{.albedo = buffers.albedo, .normal = buffers.normal, .clean_aux = clean_aux, .ldr_srgb = ldr_srgb}};
        },
        .kind = rasm_metal_denoise_kind_beauty,
        .allowed_flags = static_cast<std::uint32_t>(rasm_metal_denoise_flags_clean_aux | rasm_metal_denoise_flags_ldr_srgb),
    },
    Kind_entry{
        .decode = [](const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) static -> std::expected<Denoise_mode, Failure> {
            return buffers.albedo != nil || buffers.normal != nil ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
                                                                  : std::expected<Denoise_mode, Failure>{Lightmap_mode{.directional = has_flag(request.flags, rasm_metal_denoise_flags_directional)}};
        },
        .kind = rasm_metal_denoise_kind_lightmap,
        .allowed_flags = static_cast<std::uint32_t>(rasm_metal_denoise_flags_directional),
    },
    Kind_entry{
        .decode = [](const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) static -> std::expected<Denoise_mode, Failure> {
            return buffers.albedo != nil || buffers.normal != nil || request.input_scale != 0.0F ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
                                                                                                 : std::expected<Denoise_mode, Failure>{Auxiliary_mode{.channel = Auxiliary_channel::albedo}};
        },
        .kind = rasm_metal_denoise_kind_albedo,
        .allowed_flags = static_cast<std::uint32_t>(rasm_metal_denoise_flags_none),
    },
    Kind_entry{
        .decode = [](const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) static -> std::expected<Denoise_mode, Failure> {
            return buffers.albedo != nil || buffers.normal != nil || request.input_scale != 0.0F ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
                                                                                                 : std::expected<Denoise_mode, Failure>{Auxiliary_mode{.channel = Auxiliary_channel::normal}};
        },
        .kind = rasm_metal_denoise_kind_normal,
        .allowed_flags = static_cast<std::uint32_t>(rasm_metal_denoise_flags_none),
    },
};

auto oidn_failure(oidn::Error error, std::string_view message, rasm_metal_status fallback) -> Failure {
    const auto status = status_of(error);
    return Failure{.status = status == rasm_metal_status_done ? fallback : status, .message = std::string{message}};
}

auto device_failure(oidn::DeviceRef& device, rasm_metal_status fallback) -> Failure {
    const char* message = nullptr;
    const auto error = device.getError(message);
    return oidn_failure(error, message != nullptr ? message : "", fallback);
}

auto check_device(oidn::DeviceRef& device) -> std::expected<void, Failure> {
    const char* message = nullptr;
    const auto error = device.getError(message);
    return error == oidn::Error::None ? std::expected<void, Failure>{} : std::unexpected{oidn_failure(error, message != nullptr ? message : "", rasm_metal_status_failed)};
}

auto checked_total_bytes(std::uint32_t width, std::uint32_t height, std::size_t pixel_stride) noexcept -> std::expected<std::size_t, Failure> {
    std::size_t row_bytes = 0U;
    std::size_t total_bytes = 0U;
    return width != 0U && height != 0U && !ckd_mul(&row_bytes, std::size_t{width}, pixel_stride) && !ckd_mul(&total_bytes, row_bytes, std::size_t{height})
               ? std::expected<std::size_t, Failure>{total_bytes}
               : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

auto validate_buffers(const Denoise_buffers& buffers, std::size_t required_bytes) -> std::expected<Denoise_buffers, Failure> {
    const auto fits = [required_bytes](id<MTLBuffer> _Nullable buffer) { return buffer == nil || [buffer length] >= required_bytes; };
    return buffers.image != nil && [buffers.image length] >= required_bytes && fits(buffers.output) && fits(buffers.albedo) && fits(buffers.normal)
               ? std::expected<Denoise_buffers, Failure>{buffers}
               : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

auto decode_mode(const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) -> std::expected<Denoise_mode, Failure> {
    const auto found = std::ranges::find(kind_table, request.kind, &Kind_entry::kind);
    return found != kind_table.end() && (static_cast<std::uint32_t>(request.flags) & ~found->allowed_flags) == 0U ? found->decode(request, buffers)
                                                                                                                  : std::unexpected{Failure{.status = rasm_metal_status_invalid}};
}

auto decode_buffers(const rasm_metal_denoise_request& request, const Denoise_buffers& buffers, const Pixel_layout& layout, std::size_t total_bytes, oidn::Quality quality)
    -> std::expected<Denoise_request, Failure> {
    return validate_buffers(buffers, total_bytes).and_then([&](const Denoise_buffers& checked) {
        return decode_mode(request, checked).transform([&](Denoise_mode mode) {
            const auto color = static_cast<id<MTLBuffer> _Nonnull>(checked.image);
            return Denoise_request{
                .image = color,
                .output = checked.output != nil ? static_cast<id<MTLBuffer> _Nonnull>(checked.output) : color,
                .layout = layout,
                .width = request.width,
                .height = request.height,
                .input_scale = request.input_scale,
                .quality = quality,
                .mode = std::move(mode),
            };
        });
    });
}

auto decode_request(const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) -> std::expected<Denoise_request, Failure> {
    return request.reserved != 0U || !std::isfinite(request.input_scale) || request.input_scale < 0.0F
               ? std::unexpected{Failure{.status = rasm_metal_status_invalid}}
               : pixel_layout_of(request.format).and_then([&](Pixel_layout layout) {
                     return checked_total_bytes(request.width, request.height, layout.stride).and_then([&](std::size_t total_bytes) {
                         return quality_of(request.quality).and_then([&](oidn::Quality quality) { return decode_buffers(request, buffers, layout, total_bytes, quality); });
                     });
                 });
}

auto create_filter(oidn::DeviceRef& device, Oidn_filter kind) -> std::expected<oidn::FilterRef, Failure> {
    oidn::FilterRef filter = device.newFilter(filter_names[std::to_underlying(kind)]);
    return filter ? std::expected<oidn::FilterRef, Failure>{std::move(filter)} : std::unexpected{device_failure(device, rasm_metal_status_failed)};
}

auto map_buffer(oidn::DeviceRef& device, id<MTLBuffer> _Nonnull buffer) -> std::expected<oidn::BufferRef, Failure> {
    oidn::BufferRef mapped = device.newBuffer(buffer);
    return mapped ? std::expected<oidn::BufferRef, Failure>{std::move(mapped)} : std::unexpected{device_failure(device, rasm_metal_status_failed)};
}

auto bind_image(oidn::DeviceRef& device, oidn::FilterRef& filter, Oidn_channel channel, id<MTLBuffer> _Nonnull buffer, const Denoise_request& request) -> std::expected<void, Failure> {
    return map_buffer(device, buffer).transform([&](const oidn::BufferRef& mapped) {
        filter.setImage(channel_names[std::to_underlying(channel)], mapped, request.layout.format, request.width, request.height, 0U, request.layout.stride);
    });
}

auto bind_optional_image(oidn::DeviceRef& device, oidn::FilterRef& filter, Oidn_channel channel, id<MTLBuffer> _Nullable buffer, const Denoise_request& request) -> std::expected<void, Failure> {
    return buffer != nil ? bind_image(device, filter, channel, static_cast<id<MTLBuffer> _Nonnull>(buffer), request) : std::expected<void, Failure>{};
}

auto bind_primary_and_output(oidn::DeviceRef& device, oidn::FilterRef& filter, Oidn_channel primary_channel, const Denoise_request& request) -> std::expected<void, Failure> {
    return map_buffer(device, request.image).and_then([&](const oidn::BufferRef& input) -> std::expected<void, Failure> {
        filter.setImage(channel_names[std::to_underlying(primary_channel)], input, request.layout.format, request.width, request.height, 0U, request.layout.stride);
        if (request.output == request.image) {
            filter.setImage(channel_names[std::to_underlying(Oidn_channel::output)], input, request.layout.format, request.width, request.height, 0U, request.layout.stride);
            return {};
        }
        return bind_image(device, filter, Oidn_channel::output, request.output, request);
    });
}

auto apply_input_scale(oidn::FilterRef& filter, float input_scale) -> void {
    if (input_scale > 0.0F) {
        filter.set("inputScale", input_scale);
    }
}

auto apply_mode(oidn::DeviceRef& device, oidn::FilterRef& filter, const Denoise_request& request) -> std::expected<void, Failure> {
    return request.mode.visit(Overloaded{
        [&](const Beauty_mode& beauty) {
            return bind_optional_image(device, filter, Oidn_channel::albedo, beauty.albedo, request)
                .and_then([&] { return bind_optional_image(device, filter, Oidn_channel::normal, beauty.normal, request); })
                .transform([&] {
                    filter.set("hdr", !beauty.ldr_srgb);
                    filter.set("srgb", beauty.ldr_srgb);
                    filter.set("cleanAux", beauty.clean_aux);
                    apply_input_scale(filter, request.input_scale);
                });
        },
        [&](const Lightmap_mode& lightmap) -> std::expected<void, Failure> {
            filter.set("directional", lightmap.directional);
            apply_input_scale(filter, request.input_scale);
            return {};
        },
        [](const Auxiliary_mode&) static noexcept -> std::expected<void, Failure> { return {}; },
    });
}

auto build_filter(oidn::DeviceRef& device, const Denoise_request& request) -> std::expected<oidn::FilterRef, Failure> {
    const auto filter_kind = request.mode.visit<Oidn_filter>(Overloaded{
        [](const Beauty_mode&) static noexcept { return Oidn_filter::rt; },
        [](const Lightmap_mode&) static noexcept { return Oidn_filter::rt_lightmap; },
        [](const Auxiliary_mode&) static noexcept { return Oidn_filter::rt; },
    });
    const auto primary_channel = request.mode.visit<Oidn_channel>(Overloaded{
        [](const Beauty_mode&) static noexcept { return Oidn_channel::color; },
        [](const Lightmap_mode&) static noexcept { return Oidn_channel::color; },
        [](const Auxiliary_mode& auxiliary) static noexcept { return auxiliary.channel == Auxiliary_channel::albedo ? Oidn_channel::albedo : Oidn_channel::normal; },
    });
    return create_filter(device, filter_kind).and_then([&](oidn::FilterRef filter) {
        return bind_primary_and_output(device, filter, primary_channel, request).and_then([&] { return apply_mode(device, filter, request); }).and_then([&] {
            filter.set("quality", request.quality);
            filter.commit();
            return check_device(device).transform([&] { return std::move(filter); });
        });
    });
}

auto synchronize(rasm_metal_denoiser& denoiser) -> std::expected<void, Failure> {
    denoiser.device.sync();
    auto checked = check_device(denoiser.device);
    denoiser.submitted.clear();
    return checked;
}

auto submit_filter(rasm_metal_denoiser& denoiser, oidn::FilterRef filter) -> std::expected<void, Failure> {
    denoiser.submitted.push_back(std::move(filter));
    denoiser.submitted.back().executeAsync();
    return check_device(denoiser.device).or_else([&](Failure failure) -> std::expected<void, Failure> {
        denoiser.device.sync();
        denoiser.submitted.clear();
        return std::unexpected{std::move(failure)};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" const char* rasm_metal_error_message_read(const rasm_metal_error* _Nullable error) noexcept { return error != nullptr ? error->message : ""; }

extern "C" void rasm_metal_error_destroy(rasm_metal_error* _Nullable error) noexcept {
    if (error == nullptr || error->storage == nullptr) {
        return;
    }
    const std::unique_ptr<std::string> storage{error->storage};
    const std::unique_ptr<rasm_metal_error> owned{error};
}

extern "C" rasm_metal_status
rasm_metal_denoiser_create(uint64_t interface_digest, void* _Nullable command_queue, rasm_metal_denoiser* _Nullable* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        for (auto& output : rasm::denoising::borrowed(denoiser)) {
            output = nullptr;
        }
        if (denoiser == nullptr || command_queue == nullptr || interface_digest != RASM_DENOISING_INTERFACE_DIGEST) {
            return std::unexpected{Failure{.status = rasm_metal_status_invalid}};
        }
        const auto queue = (__bridge id<MTLCommandQueue>)command_queue;
        const char* cleared = nullptr;
        oidn::getError(cleared);
        oidn::DeviceRef device = oidn::newMetalDevice(queue);
        if (!device) {
            const char* create_message = nullptr;
            const auto create_error = oidn::getError(create_message);
            return std::unexpected{oidn_failure(create_error, create_message != nullptr ? create_message : "", rasm_metal_status_failed)};
        }
        device.commit();
        return check_device(device).transform([&] { *denoiser = std::make_unique<rasm_metal_denoiser>(std::move(device)).release(); });
    });
}

extern "C" void rasm_metal_denoiser_destroy(rasm_metal_denoiser* _Nullable denoiser) noexcept {
    rasm::denoising::contain([denoiser] {
        const std::unique_ptr<rasm_metal_denoiser> owned{denoiser};
        if (owned) {
            owned->device.sync();
        }
    });
}

extern "C" rasm_metal_status
rasm_metal_denoiser_execute(rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_denoise_request* _Nullable request, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        if (denoiser == nullptr || request == nullptr) {
            return std::unexpected{Failure{.status = rasm_metal_status_invalid}};
        }
        const Denoise_buffers buffers{
            .image = (__bridge id<MTLBuffer>)request->image_buffer,
            .output = (__bridge id<MTLBuffer>)request->output_buffer,
            .albedo = (__bridge id<MTLBuffer>)request->albedo_buffer,
            .normal = (__bridge id<MTLBuffer>)request->normal_buffer,
        };
        const std::scoped_lock lock{denoiser->mutex};
        return decode_request(*request, buffers).and_then([&](const Denoise_request& job) { return build_filter(denoiser->device, job); }).and_then([&](oidn::FilterRef filter) {
            return submit_filter(*denoiser, std::move(filter));
        });
    });
}

extern "C" rasm_metal_status rasm_metal_denoiser_sync(rasm_metal_denoiser* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [&] -> std::expected<void, Failure> {
        if (denoiser == nullptr) {
            return std::unexpected{Failure{.status = rasm_metal_status_invalid}};
        }
        const std::scoped_lock lock{denoiser->mutex};
        return synchronize(*denoiser);
    });
}
