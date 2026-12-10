#if !__has_feature(objc_arc)
#error "libs/cpp/metal/denoise.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#include <OpenImageDenoise/oidn.hpp>
#include <stdckdint.h>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "metal/bridge.h"
#include "metal/error.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t pixel_stride = 4U * sizeof(float);

// --- [MODELS] --------------------------------------------------------------------------

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

struct Beauty_mode {
    id<MTLBuffer> _Nullable albedo;
    id<MTLBuffer> _Nullable normal;
    bool clean_aux;
};

struct Lightmap_mode {
    bool directional;
};

struct Auxiliary_mode {
    std::string channel;
};

using Denoise_mode = std::variant<Beauty_mode, Lightmap_mode, Auxiliary_mode>;

struct Denoise_buffers {
    id<MTLBuffer> _Nullable image;
    id<MTLBuffer> _Nullable albedo;
    id<MTLBuffer> _Nullable normal;
};

struct Denoise_request {
    id<MTLBuffer> _Nonnull image;
    uint32_t width;
    uint32_t height;
    oidn::Quality quality;
    Denoise_mode mode;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct rasm_metal_denoiser {
    oidn::DeviceRef device;
    std::mutex mutex{};
    std::vector<oidn::FilterRef> submitted{};

    explicit rasm_metal_denoiser(oidn::DeviceRef device_in) noexcept
        : device(std::move(device_in)) {}
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

using rasm::metal::Metal_failure;

constexpr auto status_of(oidn::Error error) noexcept -> rasm_metal_status {
    switch (error) {
    case oidn::Error::None:
        return rasm_metal_status_done;
    case oidn::Error::OutOfMemory:
        return rasm_metal_status_out_of_memory;
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return rasm_metal_status_invalid;
    case oidn::Error::UnsupportedHardware:
        return rasm_metal_status_unsupported;
    case oidn::Error::Unknown:
    case oidn::Error::Cancelled:
        break;
    }
    return rasm_metal_status_failed;
}

constexpr auto quality_of(rasm_metal_denoise_quality quality) noexcept -> std::expected<oidn::Quality, Metal_failure> {
    switch (quality) {
    case rasm_metal_denoise_quality_fast:
        return oidn::Quality::Fast;
    case rasm_metal_denoise_quality_balanced:
        return oidn::Quality::Balanced;
    case rasm_metal_denoise_quality_high:
        return oidn::Quality::High;
    }
    return std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
}

constexpr auto has_flag(rasm_metal_denoise_flags flags, rasm_metal_denoise_flags bit) noexcept -> bool { return (flags & bit) != 0U; }

auto device_failure(oidn::DeviceRef& device, rasm_metal_status fallback) -> Metal_failure {
    const char* message = nullptr;
    const auto status = status_of(device.getError(message));
    return Metal_failure{
        .status = status == rasm_metal_status_done ? fallback : status,
        .message = message != nullptr ? std::string{message} : std::string{},
    };
}

auto check_device(oidn::DeviceRef& device) -> std::expected<void, Metal_failure> {
    const char* message = nullptr;
    const auto status = status_of(device.getError(message));
    return status == rasm_metal_status_done ? std::expected<void, Metal_failure>{}
                                            : std::unexpected{Metal_failure{.status = status, .message = message != nullptr ? std::string{message} : std::string{}}};
}

auto checked_total_bytes(uint32_t width, uint32_t height) noexcept -> std::expected<std::size_t, Metal_failure> {
    std::size_t row_bytes = 0U;
    std::size_t total_bytes = 0U;
    return width != 0U && height != 0U && !ckd_mul(&row_bytes, std::size_t{width}, pixel_stride) && !ckd_mul(&total_bytes, row_bytes, std::size_t{height})
               ? std::expected<std::size_t, Metal_failure>{total_bytes}
               : std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
}

auto validate_buffer(id<MTLBuffer> _Nullable buffer, std::size_t required_bytes) noexcept -> std::expected<id<MTLBuffer> _Nullable, Metal_failure> {
    return buffer != nil && [buffer length] < required_bytes
        ? std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}}
        : std::expected<id<MTLBuffer> _Nullable, Metal_failure>{buffer};
}

auto decode_mode(const rasm_metal_denoise_request& request, id<MTLBuffer> _Nullable albedo, id<MTLBuffer> _Nullable normal) -> std::expected<Denoise_mode, Metal_failure> {
    const bool clean_aux = has_flag(request.flags, rasm_metal_denoise_flags_clean_aux);
    const bool directional = has_flag(request.flags, rasm_metal_denoise_flags_directional);
    switch (request.kind) {
    case rasm_metal_denoise_kind_beauty:
        return directional || (normal != nil && albedo == nil) || (clean_aux && albedo == nil && normal == nil)
                   ? std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}}
                   : std::expected<Denoise_mode, Metal_failure>{Beauty_mode{.albedo = albedo, .normal = normal, .clean_aux = clean_aux}};
    case rasm_metal_denoise_kind_lightmap:
        return clean_aux || albedo != nil || normal != nil ? std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}}
                                                           : std::expected<Denoise_mode, Metal_failure>{Lightmap_mode{.directional = directional}};
    case rasm_metal_denoise_kind_albedo:
    case rasm_metal_denoise_kind_normal:
        return clean_aux || directional || albedo != nil || normal != nil
                   ? std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}}
                   : std::expected<Denoise_mode, Metal_failure>{Auxiliary_mode{.channel = request.kind == rasm_metal_denoise_kind_albedo ? "albedo" : "normal"}};
    }
    return std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
}

auto decode_image(id<MTLBuffer> _Nullable buffer, std::size_t required_bytes) noexcept -> std::expected<id<MTLBuffer> _Nonnull, Metal_failure> {
    return buffer == nil || [buffer length] < required_bytes
        ? std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}}
        : std::expected<id<MTLBuffer> _Nonnull, Metal_failure>{static_cast<id<MTLBuffer> _Nonnull>(buffer)};
}

auto decode_guides(const rasm_metal_denoise_request& request, const Denoise_buffers& buffers, std::size_t total_bytes, id<MTLBuffer> _Nonnull color, oidn::Quality quality)
    -> std::expected<Denoise_request, Metal_failure> {
    return validate_buffer(buffers.albedo, total_bytes).and_then([&](id<MTLBuffer> _Nullable albedo) {
        return validate_buffer(buffers.normal, total_bytes).and_then([&](id<MTLBuffer> _Nullable normal) {
            return decode_mode(request, albedo, normal).transform([&](Denoise_mode mode) {
                return Denoise_request{
                    .image = color,
                    .width = request.width,
                    .height = request.height,
                    .quality = quality,
                    .mode = std::move(mode),
                };
            });
        });
    });
}

auto decode_request_with_bytes(const rasm_metal_denoise_request& request, const Denoise_buffers& buffers, std::size_t total_bytes) -> std::expected<Denoise_request, Metal_failure> {
    return decode_image(buffers.image, total_bytes).and_then([&](id<MTLBuffer> _Nonnull color) {
        return quality_of(request.quality).and_then([&](oidn::Quality quality) { return decode_guides(request, buffers, total_bytes, color, quality); });
    });
}

auto decode_request(const rasm_metal_denoise_request& request, const Denoise_buffers& buffers) -> std::expected<Denoise_request, Metal_failure> {
    constexpr auto known_flags = static_cast<uint32_t>(rasm_metal_denoise_flags_clean_aux | rasm_metal_denoise_flags_directional);
    return (static_cast<uint32_t>(request.flags) & ~known_flags) != 0U
               ? std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}}
               : checked_total_bytes(request.width, request.height).and_then([&](std::size_t total_bytes) { return decode_request_with_bytes(request, buffers, total_bytes); });
}

auto create_filter(oidn::DeviceRef& device, const std::string& name) -> std::expected<oidn::FilterRef, Metal_failure> {
    oidn::FilterRef filter = device.newFilter(name.c_str());
    return filter ? std::expected<oidn::FilterRef, Metal_failure>{std::move(filter)} : std::unexpected{device_failure(device, rasm_metal_status_failed)};
}

auto bind_image(oidn::DeviceRef& device, oidn::FilterRef& filter, const std::string& channel, id<MTLBuffer> _Nonnull buffer, uint32_t width, uint32_t height) -> std::expected<void, Metal_failure> {
    const oidn::BufferRef mapped = device.newBuffer(buffer);
    if (!mapped) {
        return std::unexpected{device_failure(device, rasm_metal_status_failed)};
    }
    filter.setImage(channel.c_str(), mapped, oidn::Format::Float3, width, height, 0U, pixel_stride);
    return {};
}

auto bind_optional_image(oidn::DeviceRef& device, oidn::FilterRef& filter, const std::string& channel, id<MTLBuffer> _Nullable buffer, uint32_t width, uint32_t height)
    -> std::expected<void, Metal_failure> {
    return buffer != nil ? bind_image(device, filter, channel, static_cast<id<MTLBuffer> _Nonnull>(buffer), width, height) : std::expected<void, Metal_failure>{};
}

auto apply_mode(oidn::DeviceRef& device, oidn::FilterRef& filter, const Denoise_request& request) -> std::expected<void, Metal_failure> {
    return request.mode.visit(Overloaded{
        [&](const Beauty_mode& beauty) {
            return bind_optional_image(device, filter, "albedo", beauty.albedo, request.width, request.height)
                .and_then([&] { return bind_optional_image(device, filter, "normal", beauty.normal, request.width, request.height); })
                .transform([&] {
                    filter.set("hdr", true);
                    filter.set("cleanAux", beauty.clean_aux);
                });
        },
        [&](const Lightmap_mode& lightmap) -> std::expected<void, Metal_failure> {
            filter.set("directional", lightmap.directional);
            return {};
        },
        [&](const Auxiliary_mode&) -> std::expected<void, Metal_failure> { return {}; },
    });
}

auto build_filter(oidn::DeviceRef& device, const Denoise_request& request) -> std::expected<oidn::FilterRef, Metal_failure> {
    const std::string filter_name = request.mode.visit(Overloaded{
        [](const Beauty_mode&) -> std::string { return "RT"; },
        [](const Lightmap_mode&) -> std::string { return "RTLightmap"; },
        [](const Auxiliary_mode&) -> std::string { return "RT"; },
    });
    const std::string primary_channel = request.mode.visit(Overloaded{
        [](const Beauty_mode&) -> std::string { return "color"; },
        [](const Lightmap_mode&) -> std::string { return "color"; },
        [](const Auxiliary_mode& auxiliary) -> std::string { return auxiliary.channel; },
    });
    return create_filter(device, filter_name).and_then([&](oidn::FilterRef filter) {
        return bind_image(device, filter, primary_channel, request.image, request.width, request.height)
            .and_then([&] { return bind_image(device, filter, "output", request.image, request.width, request.height); })
            .and_then([&] { return apply_mode(device, filter, request); })
            .and_then([&] {
                filter.set("quality", request.quality);
                filter.commit();
                return check_device(device).transform([&] { return std::move(filter); });
            });
    });
}

auto synchronize(rasm_metal_denoiser& denoiser) -> std::expected<void, Metal_failure> {
    denoiser.device.sync();
    auto checked = check_device(denoiser.device);
    denoiser.submitted.clear();
    return checked;
}

auto submit_filter(rasm_metal_denoiser& denoiser, oidn::FilterRef filter) -> std::expected<void, Metal_failure> {
    denoiser.submitted.reserve(denoiser.submitted.size() + 1U);
    filter.executeAsync();
    return check_device(denoiser.device).transform([&] { denoiser.submitted.push_back(std::move(filter)); }).or_else([&](Metal_failure failure) -> std::expected<void, Metal_failure> {
        denoiser.device.sync();
        return std::unexpected{std::move(failure)};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" const char* rasm_metal_error_message_read(const rasm_metal_error* _Nullable error) noexcept { return error != nullptr ? error->message.c_str() : ""; }

extern "C" void rasm_metal_error_destroy(rasm_metal_error* _Nullable error) noexcept { const std::unique_ptr<rasm_metal_error> owned{error}; }

extern "C" rasm_metal_status
rasm_metal_denoiser_create(uint64_t interface_digest, void* _Nullable command_queue, rasm_metal_denoiser* _Nullable* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::metal::boundary(rasm::metal::borrowed(error), [&] -> std::expected<void, Metal_failure> {
        for (auto& output : rasm::metal::borrowed(denoiser)) {
            output = nullptr;
        }
        if (denoiser == nullptr || command_queue == nullptr || interface_digest != RASM_METAL_INTERFACE_DIGEST) {
            return std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
        }
        const auto queue = (__bridge id<MTLCommandQueue>)command_queue;
        const char* cleared = nullptr;
        oidn::getError(cleared);
        oidn::DeviceRef device = oidn::newMetalDevice(queue);
        if (!device) {
            const char* create_message = nullptr;
            const auto status = status_of(oidn::getError(create_message));
            return std::unexpected{Metal_failure{
                .status = status == rasm_metal_status_done ? rasm_metal_status_failed : status,
                .message = create_message != nullptr ? std::string{create_message} : std::string{},
            }};
        }
        device.commit();
        return check_device(device).transform([&] { *denoiser = std::make_unique<rasm_metal_denoiser>(std::move(device)).release(); });
    });
}

extern "C" void rasm_metal_denoiser_destroy(rasm_metal_denoiser* _Nullable denoiser) noexcept {
    @autoreleasepool {
        const std::unique_ptr<rasm_metal_denoiser> owned{denoiser};
    }
}

extern "C" rasm_metal_status
rasm_metal_denoiser_execute(rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_denoise_request* _Nullable request, rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::metal::boundary(rasm::metal::borrowed(error), [&] -> std::expected<void, Metal_failure> {
        if (denoiser == nullptr || request == nullptr) {
            return std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
        }
        const Denoise_buffers buffers{
            .image = (__bridge id<MTLBuffer>)request->image_buffer,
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
    return rasm::metal::boundary(rasm::metal::borrowed(error), [&] -> std::expected<void, Metal_failure> {
        if (denoiser == nullptr) {
            return std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
        }
        const std::scoped_lock lock{denoiser->mutex};
        return synchronize(*denoiser);
    });
}
