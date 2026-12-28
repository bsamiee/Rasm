#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>

#include "graphics/reconstruction/denoising/denoiser.h"
#include "graphics/reconstruction/denoising/status.hpp"

using graphics::scheduling::target_of;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Descriptor>
auto create_descriptor() -> std::expected<void*, graphics::denoising::Failure> {
    return graphics::scheduling::required([Descriptor new], nil, "MetalFX could not initialize the descriptor").transform([](Descriptor* created) static { return (__bridge_retained void*)created; });
}

}

extern "C" metal_status metal_fx_spatial_descriptor_create(void* _Nullable* _Nullable descriptor, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::report_handle(target_of(descriptor), target_of(error), create_descriptor<MTLFXSpatialScalerDescriptor>);
}

extern "C" metal_status metal_fx_temporal_descriptor_create(void* _Nullable* _Nullable descriptor, const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::report_handle(target_of(descriptor), target_of(error), create_descriptor<MTLFXTemporalScalerDescriptor>);
}
