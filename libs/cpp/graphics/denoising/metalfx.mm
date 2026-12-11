#if !__has_feature(objc_arc)
#error "libs/cpp/graphics/denoising/metalfx.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>

#include <expected>
#include <format>
#include <string_view>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/error.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::cold]] auto allocation_failure(const std::string_view name) -> rasm::denoising::Failure {
    return rasm::denoising::Failure{.status = rasm_metal_status_failed, .message = std::format("{} allocation returned nil", name)};
}

template <typename Descriptor>
auto create_descriptor(const std::string_view name) -> std::expected<void* _Nullable, rasm::denoising::Failure> {
    const id descriptor = [Descriptor new];
    return descriptor != nil ? std::expected<void* _Nullable, rasm::denoising::Failure>{(__bridge_retained void*)descriptor} : std::unexpected{allocation_failure(name)};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" void* _Nullable rasm_metal_fx_spatial_descriptor_create(rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [] static { return create_descriptor<MTLFXSpatialScalerDescriptor>("MTLFXSpatialScalerDescriptor"); });
}

extern "C" void* _Nullable rasm_metal_fx_temporal_descriptor_create(rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::denoising::boundary(rasm::denoising::borrowed(error), [] static { return create_descriptor<MTLFXTemporalScalerDescriptor>("MTLFXTemporalScalerDescriptor"); });
}
