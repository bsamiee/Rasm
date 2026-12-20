#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>

#include <expected>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/errors.hpp"

namespace {

template <typename Descriptor>
auto create_descriptor() -> std::expected<void* _Nullable, metal_error> {
    Descriptor* const descriptor = [Descriptor new];
    return descriptor != nil ? std::expected<void* _Nullable, metal_error>{(__bridge_retained void*)descriptor}
                             : graphics::denoising::failure("MetalFX could not initialize the scaler descriptor");
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" void* _Nullable metal_fx_spatial_descriptor_create(const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, create_descriptor<MTLFXSpatialScalerDescriptor>).value_or(nullptr);
}

extern "C" void* _Nullable metal_fx_temporal_descriptor_create(const metal_error* _Nullable* _Nullable error) noexcept {
    return graphics::denoising::boundary(error, create_descriptor<MTLFXTemporalScalerDescriptor>).value_or(nullptr);
}
