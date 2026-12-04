#import <Metal/Metal.h>
#include <OpenImageDenoise/oidn.hpp>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>
#include <vector>

#include "metal/bridge.h"

// --- [MODELS] --------------------------------------------------------------------------

struct RasmMetalDenoiser {
    oidn::DeviceRef device;
    std::vector<oidn::FilterRef> submitted;
};

namespace rasm::metal {

namespace {

struct Role {
    const char* _Nonnull filter;
    const char* _Nonnull image;
    bool hdr;
};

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

constexpr auto role_of(RasmMetalDenoiseKind kind) noexcept -> std::expected<Role, RasmMetalStatus> {
    switch (kind) {
    case RasmMetalDenoiseKindBeauty:
        return Role{.filter = "RT", .image = "color", .hdr = true};
    case RasmMetalDenoiseKindLightmap:
        return Role{.filter = "RTLightmap", .image = "color", .hdr = false};
    case RasmMetalDenoiseKindAlbedo:
        return Role{.filter = "RT", .image = "albedo", .hdr = false};
    case RasmMetalDenoiseKindNormal:
        return Role{.filter = "RT", .image = "normal", .hdr = false};
    }
    return std::unexpected{RasmMetalStatusInvalid};
}

constexpr auto quality_of(RasmMetalDenoiseQuality quality) noexcept -> std::expected<oidn::Quality, RasmMetalStatus> {
    switch (quality) {
    case RasmMetalDenoiseQualityFast:
        return oidn::Quality::Fast;
    case RasmMetalDenoiseQualityBalanced:
        return oidn::Quality::Balanced;
    case RasmMetalDenoiseQualityHigh:
        return oidn::Quality::High;
    }
    return std::unexpected{RasmMetalStatusInvalid};
}

constexpr auto has_flag(RasmMetalDenoiseFlags flags, RasmMetalDenoiseFlags bit) noexcept -> bool { return (flags & bit) != 0U; }

auto denoise(const oidn::DeviceRef& device, const RasmMetalDenoiseRequest& request, Role role, oidn::Quality quality) -> oidn::FilterRef {
    constexpr std::size_t pixel_stride = 4U * sizeof(float);
    oidn::FilterRef filter = device.newFilter(role.filter);
    const auto bind = [&](const char* _Nonnull name, const oidn::BufferRef& buffer) {
        filter.setImage(name, buffer, oidn::Format::Float3, request.width, request.height, 0U, pixel_stride, request.width * pixel_stride);
    };
    const oidn::BufferRef image = device.newBuffer((__bridge id<MTLBuffer>)request.image_buffer);
    bind(role.image, image);
    bind("output", image);
    if (request.albedo_buffer != nullptr) {
        bind("albedo", device.newBuffer((__bridge id<MTLBuffer>)request.albedo_buffer));
    }
    if (request.normal_buffer != nullptr) {
        bind("normal", device.newBuffer((__bridge id<MTLBuffer>)request.normal_buffer));
    }
    if (role.hdr) {
        filter.set("hdr", true);
    }
    if (has_flag(request.flags, RasmMetalDenoiseFlagsCleanAux)) {
        filter.set("cleanAux", true);
    }
    if (has_flag(request.flags, RasmMetalDenoiseFlagsDirectional)) {
        filter.set("directional", true);
    }
    filter.set("quality", quality);
    filter.commit();
    filter.executeAsync();
    return filter;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmMetalStatus rasm_metal_denoiser_create(uint64_t interface_digest, void* command_queue, RasmMetalDenoiser* _Nullable* _Nonnull denoiser) noexcept {
    if (interface_digest != RASM_METAL_INTERFACE_DIGEST) {
        return RasmMetalStatusInvalid;
    }
    oidn::DeviceRef device = oidn::newMetalDevice((__bridge id<MTLCommandQueue>)command_queue);
    device.commit();
    const RasmMetalStatus status = status_of(device.getError());
    if (status == RasmMetalStatusDone) {
        *denoiser = std::make_unique<RasmMetalDenoiser>(std::move(device)).release();
    }
    return status;
}

extern "C" void rasm_metal_denoiser_destroy(RasmMetalDenoiser* denoiser) noexcept { const std::unique_ptr<RasmMetalDenoiser> owned{denoiser}; }

extern "C" RasmMetalStatus rasm_metal_denoiser_execute(RasmMetalDenoiser* denoiser, const RasmMetalDenoiseRequest* request, const char* _Nullable* _Nonnull message) noexcept {
    const auto role = role_of(request->kind);
    const auto quality = quality_of(request->quality);
    if (!role || !quality) {
        *message = nullptr;
        return RasmMetalStatusInvalid;
    }
    oidn::FilterRef filter = denoise(denoiser->device, *request, *role, *quality);
    const RasmMetalStatus status = status_of(denoiser->device.getError(*message));
    if (status == RasmMetalStatusDone) {
        denoiser->submitted.push_back(std::move(filter));
    }
    return status;
}

extern "C" RasmMetalStatus rasm_metal_denoiser_sync(RasmMetalDenoiser* denoiser, const char* _Nullable* _Nonnull message) noexcept {
    denoiser->device.sync();
    denoiser->submitted.clear();
    return status_of(denoiser->device.getError(*message));
}

}
