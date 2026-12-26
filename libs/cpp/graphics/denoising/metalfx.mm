#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/status.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Descriptor>
auto create_descriptor() -> std::expected<void*, graphics::denoising::Failure> {
    return graphics::scheduling::required([Descriptor new], nil, "MetalFX could not initialize the descriptor").transform([](Descriptor* created) static { return (__bridge_retained void*)created; });
}

}

extern "C" void* _Nullable metal_fx_spatial_descriptor_create(const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::return_handle(graphics::scheduling::target_of(error), create_descriptor<MTLFXSpatialScalerDescriptor>);
}

extern "C" void* _Nullable metal_fx_temporal_descriptor_create(const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::return_handle(graphics::scheduling::target_of(error), create_descriptor<MTLFXTemporalScalerDescriptor>);
}
