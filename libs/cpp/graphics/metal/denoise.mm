#import <Metal/Metal.h>
#include <OpenImageDenoise/oidn.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "metal/bridge.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Diagnostic = std::optional<const char* _Nullable&>;

// --- [MODELS] --------------------------------------------------------------------------

struct Role {
    const char* _Nonnull filter;
    const char* _Nonnull image;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct rasm_metal_denoiser {
    oidn::DeviceRef device;
    std::vector<oidn::FilterRef> submitted{};
    std::string error_message{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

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

auto checked(rasm_metal_denoiser& denoiser, Diagnostic message, const auto& operation, rasm_metal_status primary = rasm_metal_status_done) noexcept -> rasm_metal_status {
    auto status = rasm_metal_status_done;
    try {
        operation();
    } catch (const std::bad_alloc&) {
        status = rasm_metal_status_out_of_memory;
    } catch (...) {
        status = rasm_metal_status_failed;
    }
    try {
        const char* error = nullptr;
        if (const auto recorded = status_of(denoiser.device.getError(error)); recorded != rasm_metal_status_done) {
            status = recorded;
            if (primary == rasm_metal_status_done && message && error != nullptr) {
                denoiser.error_message = error;
                *message = denoiser.error_message.c_str();
            }
        }
    } catch (const std::bad_alloc&) {
        if (status == rasm_metal_status_done) {
            status = rasm_metal_status_out_of_memory;
        }
    } catch (...) {
        if (status == rasm_metal_status_done) {
            status = rasm_metal_status_failed;
        }
    }
    return primary == rasm_metal_status_done ? status : primary;
}

auto synchronize(rasm_metal_denoiser& denoiser, Diagnostic message, rasm_metal_status primary = rasm_metal_status_done) noexcept -> rasm_metal_status {
    const auto wait = [&] { denoiser.device.sync(); };
    const auto status = checked(denoiser, message, wait);
    const auto first = primary == rasm_metal_status_done ? status : primary;
    if (status != rasm_metal_status_done && checked(denoiser, std::nullopt, wait) != rasm_metal_status_done) {
        return first;
    }
    return checked(denoiser, message, [&] { denoiser.submitted.clear(); }, first);
}

constexpr auto role_of(rasm_metal_denoise_kind kind) noexcept -> std::optional<Role> {
    switch (kind) {
    case rasm_metal_denoise_kind_beauty:
        return Role{.filter = "RT", .image = "color"};
    case rasm_metal_denoise_kind_lightmap:
        return Role{.filter = "RTLightmap", .image = "color"};
    case rasm_metal_denoise_kind_albedo:
        return Role{.filter = "RT", .image = "albedo"};
    case rasm_metal_denoise_kind_normal:
        return Role{.filter = "RT", .image = "normal"};
    }
    return std::nullopt;
}

constexpr auto quality_of(rasm_metal_denoise_quality quality) noexcept -> std::optional<oidn::Quality> {
    switch (quality) {
    case rasm_metal_denoise_quality_fast:
        return oidn::Quality::Fast;
    case rasm_metal_denoise_quality_balanced:
        return oidn::Quality::Balanced;
    case rasm_metal_denoise_quality_high:
        return oidn::Quality::High;
    }
    return std::nullopt;
}

constexpr auto has_flag(rasm_metal_denoise_flags flags, rasm_metal_denoise_flags bit) noexcept -> bool { return (flags & bit) != 0U; }

auto configure(oidn::FilterRef& filter, const oidn::DeviceRef& device, const rasm_metal_denoise_request& request, Role role, oidn::Quality quality) -> void {
    filter = device.newFilter(role.filter);
    if (!filter) {
        return;
    }
    constexpr std::size_t pixel_stride = 4U * sizeof(float);
    const auto bind = [&](const char* _Nonnull name, const oidn::BufferRef& buffer) { filter.setImage(name, buffer, oidn::Format::Float3, request.width, request.height, 0U, pixel_stride); };
    const oidn::BufferRef image = device.newBuffer((__bridge id<MTLBuffer>)request.image_buffer);
    if (!image) {
        return;
    }
    bind(role.image, image);
    bind("output", image);
    for (const auto& [name, handle] : std::array{std::pair{"albedo", request.albedo_buffer}, std::pair{"normal", request.normal_buffer}}) {
        if (handle == nullptr) {
            continue;
        }
        const oidn::BufferRef guide = device.newBuffer((__bridge id<MTLBuffer>)handle);
        if (!guide) {
            return;
        }
        bind(name, guide);
    }
    if (request.kind == rasm_metal_denoise_kind_beauty) {
        filter.set("hdr", true);
    }
    if (has_flag(request.flags, rasm_metal_denoise_flags_clean_aux)) {
        filter.set("cleanAux", true);
    }
    if (has_flag(request.flags, rasm_metal_denoise_flags_directional)) {
        filter.set("directional", true);
    }
    filter.set("quality", quality);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_metal_status rasm_metal_denoiser_create(uint64_t interface_digest, void* command_queue, rasm_metal_denoiser* _Nullable* _Nonnull denoiser) noexcept {
    *denoiser = nullptr;
    if (interface_digest != RASM_METAL_INTERFACE_DIGEST) {
        return rasm_metal_status_invalid;
    }
    @autoreleasepool {
        try {
            oidn::getError();
            oidn::DeviceRef device = oidn::newMetalDevice((__bridge id<MTLCommandQueue>)command_queue);
            if (!device) {
                const auto status = status_of(oidn::getError());
                return status == rasm_metal_status_done ? rasm_metal_status_failed : status;
            }
            device.commit();
            if (const rasm_metal_status status = status_of(device.getError()); status != rasm_metal_status_done) {
                return status;
            }
            *denoiser = std::make_unique<rasm_metal_denoiser>(std::move(device)).release();
            return rasm_metal_status_done;
        } catch (const std::bad_alloc&) {
            return rasm_metal_status_out_of_memory;
        } catch (...) {
            return rasm_metal_status_failed;
        }
    }
}

extern "C" void rasm_metal_denoiser_destroy(rasm_metal_denoiser* denoiser) noexcept {
    @autoreleasepool {
        const std::unique_ptr<rasm_metal_denoiser> owned{denoiser};
    }
}

extern "C" rasm_metal_status rasm_metal_denoiser_execute(rasm_metal_denoiser* denoiser, const rasm_metal_denoise_request* request, const char* _Nullable* _Nonnull message) noexcept {
    *message = nullptr;
    const auto role = role_of(request->kind);
    const auto quality = quality_of(request->quality);
    if (!role || !quality) {
        return rasm_metal_status_invalid;
    }
    @autoreleasepool {
        auto& submitted = denoiser->submitted;
        try {
            submitted.emplace_back();
        } catch (const std::bad_alloc&) {
            return rasm_metal_status_out_of_memory;
        } catch (...) {
            return rasm_metal_status_failed;
        }
        auto& filter = submitted.back();
        auto status = checked(*denoiser, *message, [&] { configure(filter, denoiser->device, *request, *role, *quality); });
        if (status == rasm_metal_status_done) {
            status = filter ? checked(*denoiser, *message, [&] { filter.commit(); }) : rasm_metal_status_failed;
        }
        if (status != rasm_metal_status_done) {
            return checked(*denoiser, std::nullopt, [&] { submitted.pop_back(); }, status);
        }
        status = checked(*denoiser, *message, [&] { filter.executeAsync(); });
        return status == rasm_metal_status_done ? status : synchronize(*denoiser, std::nullopt, status);
    }
}

extern "C" rasm_metal_status rasm_metal_denoiser_sync(rasm_metal_denoiser* denoiser, const char* _Nullable* _Nonnull message) noexcept {
    *message = nullptr;
    @autoreleasepool {
        return synchronize(*denoiser, *message);
    }
}
