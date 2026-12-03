#import <Metal/Metal.h>
#include <OpenImageDenoise/oidn.hpp>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>

#include "metal/bridge.h"

// --- [MODELS] --------------------------------------------------------------------------

struct RasmMetalDenoiser {
    oidn::DeviceRef device;
};

namespace rasm::metal {

namespace {

struct Role {
    const char* _Nonnull filter;
    const char* _Nonnull image;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto status_of(oidn::Error error) noexcept -> RasmMetalStatus {
    switch (error) {
    case oidn::Error::None:
        return RasmMetalStatusDone;
    case oidn::Error::Cancelled:
        return RasmMetalStatusCancelled;
    case oidn::Error::OutOfMemory:
        return RasmMetalStatusOutOfMemory;
    case oidn::Error::InvalidArgument:
    case oidn::Error::InvalidOperation:
        return RasmMetalStatusInvalid;
    case oidn::Error::UnsupportedHardware:
        return RasmMetalStatusUnsupported;
    case oidn::Error::Unknown:
        break;
    }
    return RasmMetalStatusDeclined;
}

constexpr auto role_of(RasmMetalDenoiseKind kind) noexcept -> std::expected<Role, RasmMetalStatus> {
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
    return std::unexpected{RasmMetalStatusInvalid};
}

constexpr auto quality_of(RasmMetalDenoiseQuality quality) noexcept -> std::expected<oidn::Quality, RasmMetalStatus> {
    switch (quality) {
    case RasmMetalDenoiseQualityDefault:
        return oidn::Quality::Default;
    case RasmMetalDenoiseQualityFast:
        return oidn::Quality::Fast;
    case RasmMetalDenoiseQualityBalanced:
        return oidn::Quality::Balanced;
    case RasmMetalDenoiseQualityHigh:
        return oidn::Quality::High;
    }
    return std::unexpected{RasmMetalStatusInvalid};
}

constexpr auto has_flag(RasmMetalDenoiseFlags flags, RasmMetalDenoiseFlagBits bit) noexcept -> bool { return (flags & static_cast<RasmMetalDenoiseFlags>(bit)) != 0U; }

auto denoise(oidn::DeviceRef& device, RasmMetalDenoiseRequest request, Role role, oidn::Quality quality) -> RasmMetalStatus {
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
    if (has_flag(request.flags, RasmMetalDenoiseFlagBitsHdr)) {
        filter.set("hdr", true);
    }
    if (has_flag(request.flags, RasmMetalDenoiseFlagBitsCleanAux)) {
        filter.set("cleanAux", true);
    }
    if (has_flag(request.flags, RasmMetalDenoiseFlagBitsDirectional)) {
        filter.set("directional", true);
    }
    filter.set("quality", quality);
    filter.setProgressMonitorFunction(
        [](void* _Nonnull context, double progress) {
            const auto& monitored = *static_cast<const RasmMetalDenoiseRequest*>(context);
            return monitored.progress == nullptr || monitored.progress(monitored.progress_context, progress) != 0U;
        },
        &request);
    filter.commit();
    filter.execute();
    return status_of(device.getError());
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

extern "C" RasmMetalStatus rasm_metal_denoiser_execute(RasmMetalDenoiser* denoiser, const RasmMetalDenoiseRequest* request) noexcept {
    const auto role = role_of(request->kind);
    const auto quality = quality_of(request->quality);
    return role && quality ? denoise(denoiser->device, *request, *role, *quality) : RasmMetalStatusInvalid;
}

}
