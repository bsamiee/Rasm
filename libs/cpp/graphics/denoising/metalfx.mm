#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>
#import <objc/runtime.h>

#include <expected>
#include <format>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/error.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Descriptor>
auto create_descriptor() -> std::expected<void* _Nullable, rasm::denoising::Failure> {
    const id descriptor = [Descriptor new];
    return descriptor != nil ? std::expected<void* _Nullable, rasm::denoising::Failure>{(__bridge_retained void*)descriptor}
                             : std::unexpected{rasm::denoising::Failure{.status = rasm_metal_status_failed, .message = std::format("{} allocation returned nil", class_getName([Descriptor class]))}};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" void* _Nullable rasm_metal_fx_spatial_descriptor_create(rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), create_descriptor<MTLFXSpatialScalerDescriptor>);
}

extern "C" void* _Nullable rasm_metal_fx_temporal_descriptor_create(rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), create_descriptor<MTLFXTemporalScalerDescriptor>);
}
