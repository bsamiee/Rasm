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

struct RasmMetalDenoiser {
    oidn::DeviceRef device;
    std::vector<oidn::FilterRef> submitted{};
    std::string error_message{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto status_of(oidn::Error error) noexcept -> RasmMetalStatus {
    switch (error) {
    case oidn::Error::None:
        return RasmMetalStatusDone;
    case oidn::Error::OutOfMemory:
        return RasmMetalStatusOutOfMemory;
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return RasmMetalStatusInvalid;
    case oidn::Error::UnsupportedHardware:
        return RasmMetalStatusUnsupported;
    case oidn::Error::Unknown:
    case oidn::Error::Cancelled:
        break;
    }
    return RasmMetalStatusFailed;
}

auto checked(RasmMetalDenoiser& denoiser, Diagnostic message, const auto& operation, RasmMetalStatus primary = RasmMetalStatusDone) noexcept -> RasmMetalStatus {
    auto status = RasmMetalStatusDone;
    try {
        operation();
    } catch (const std::bad_alloc&) {
        status = RasmMetalStatusOutOfMemory;
    } catch (...) {
        status = RasmMetalStatusFailed;
    }
    try {
        const char* error = nullptr;
        if (const auto recorded = status_of(denoiser.device.getError(error)); recorded != RasmMetalStatusDone) {
            status = recorded;
            if (primary == RasmMetalStatusDone && message && error != nullptr) {
                denoiser.error_message = error;
                *message = denoiser.error_message.c_str();
            }
        }
    } catch (const std::bad_alloc&) {
        if (status == RasmMetalStatusDone) {
            status = RasmMetalStatusOutOfMemory;
        }
    } catch (...) {
        if (status == RasmMetalStatusDone) {
            status = RasmMetalStatusFailed;
        }
    }
    return primary == RasmMetalStatusDone ? status : primary;
}

auto synchronize(RasmMetalDenoiser& denoiser, Diagnostic message, RasmMetalStatus primary = RasmMetalStatusDone) noexcept -> RasmMetalStatus {
    const auto wait = [&] { denoiser.device.sync(); };
    const auto status = checked(denoiser, message, wait);
    const auto first = primary == RasmMetalStatusDone ? status : primary;
    if (status != RasmMetalStatusDone && checked(denoiser, std::nullopt, wait) != RasmMetalStatusDone) {
        return first;
    }
    return checked(denoiser, message, [&] { denoiser.submitted.clear(); }, first);
}

constexpr auto role_of(RasmMetalDenoiseKind kind) noexcept -> std::optional<Role> {
    switch (kind) {
    case RasmMetalDenoiseKindBeauty:
        return Role{.filter = "RT", .image = "color"};
    case RasmMetalDenoiseKindLightmap:
        return Role{.filter = "RTLightmap", .image = "color"};
    case RasmMetalDenoiseKindAlbedo:
        return Role{.filter = "RT", .image = "albedo"};
    case RasmMetalDenoiseKindNormal:
        return Role{.filter = "RT", .image = "normal"};
    }
    return std::nullopt;
}

constexpr auto quality_of(RasmMetalDenoiseQuality quality) noexcept -> std::optional<oidn::Quality> {
    switch (quality) {
    case RasmMetalDenoiseQualityFast:
        return oidn::Quality::Fast;
    case RasmMetalDenoiseQualityBalanced:
        return oidn::Quality::Balanced;
    case RasmMetalDenoiseQualityHigh:
        return oidn::Quality::High;
    }
    return std::nullopt;
}

constexpr auto has_flag(RasmMetalDenoiseFlags flags, RasmMetalDenoiseFlags bit) noexcept -> bool { return (flags & bit) != 0U; }

auto configure(oidn::FilterRef& filter, const oidn::DeviceRef& device, const RasmMetalDenoiseRequest& request, Role role, oidn::Quality quality) -> void {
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
    if (request.kind == RasmMetalDenoiseKindBeauty) {
        filter.set("hdr", true);
    }
    if (has_flag(request.flags, RasmMetalDenoiseFlagsCleanAux)) {
        filter.set("cleanAux", true);
    }
    if (has_flag(request.flags, RasmMetalDenoiseFlagsDirectional)) {
        filter.set("directional", true);
    }
    filter.set("quality", quality);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmMetalStatus rasm_metal_denoiser_create(uint64_t interface_digest, void* command_queue, RasmMetalDenoiser* _Nullable* _Nonnull denoiser) noexcept {
    *denoiser = nullptr;
    if (interface_digest != RASM_METAL_INTERFACE_DIGEST) {
        return RasmMetalStatusInvalid;
    }
    @autoreleasepool {
        try {
            oidn::getError();
            oidn::DeviceRef device = oidn::newMetalDevice((__bridge id<MTLCommandQueue>)command_queue);
            if (!device) {
                const auto status = status_of(oidn::getError());
                return status == RasmMetalStatusDone ? RasmMetalStatusFailed : status;
            }
            device.commit();
            if (const RasmMetalStatus status = status_of(device.getError()); status != RasmMetalStatusDone) {
                return status;
            }
            *denoiser = std::make_unique<RasmMetalDenoiser>(std::move(device)).release();
            return RasmMetalStatusDone;
        } catch (const std::bad_alloc&) {
            return RasmMetalStatusOutOfMemory;
        } catch (...) {
            return RasmMetalStatusFailed;
        }
    }
}

extern "C" void rasm_metal_denoiser_destroy(RasmMetalDenoiser* denoiser) noexcept {
    @autoreleasepool {
        const std::unique_ptr<RasmMetalDenoiser> owned{denoiser};
    }
}

extern "C" RasmMetalStatus rasm_metal_denoiser_execute(RasmMetalDenoiser* denoiser, const RasmMetalDenoiseRequest* request, const char* _Nullable* _Nonnull message) noexcept {
    *message = nullptr;
    const auto role = role_of(request->kind);
    const auto quality = quality_of(request->quality);
    if (!role || !quality) {
        return RasmMetalStatusInvalid;
    }
    @autoreleasepool {
        auto& submitted = denoiser->submitted;
        try {
            submitted.emplace_back();
        } catch (const std::bad_alloc&) {
            return RasmMetalStatusOutOfMemory;
        } catch (...) {
            return RasmMetalStatusFailed;
        }
        auto& filter = submitted.back();
        auto status = checked(*denoiser, *message, [&] { configure(filter, denoiser->device, *request, *role, *quality); });
        if (status == RasmMetalStatusDone) {
            status = filter ? checked(*denoiser, *message, [&] { filter.commit(); }) : RasmMetalStatusFailed;
        }
        if (status != RasmMetalStatusDone) {
            return checked(*denoiser, std::nullopt, [&] { submitted.pop_back(); }, status);
        }
        status = checked(*denoiser, *message, [&] { filter.executeAsync(); });
        return status == RasmMetalStatusDone ? status : synchronize(*denoiser, std::nullopt, status);
    }
}

extern "C" RasmMetalStatus rasm_metal_denoiser_sync(RasmMetalDenoiser* denoiser, const char* _Nullable* _Nonnull message) noexcept {
    *message = nullptr;
    @autoreleasepool {
        return synchronize(*denoiser, *message);
    }
}
