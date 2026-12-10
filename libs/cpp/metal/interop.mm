#if !__has_feature(objc_arc)
#error "libs/cpp/metal/interop.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>

#include <expected>
#include <string>
#include <string_view>

#include "metal/bridge.h"
#include "metal/error.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Descriptor>
auto create_descriptor(const std::string_view name) -> std::expected<void* _Nullable, rasm::metal::Metal_failure> {
    const id descriptor = [Descriptor new];
    return descriptor != nil ? std::expected<void* _Nullable, rasm::metal::Metal_failure>{(__bridge_retained void*)descriptor}
                             : std::unexpected{rasm::metal::Metal_failure{.status = rasm_metal_status_failed, .message = std::string{name} + " allocation returned nil"}};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" void* _Nullable rasm_metal_fx_spatial_descriptor_create(rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::metal::boundary(rasm::metal::borrowed(error), [] { return create_descriptor<MTLFXSpatialScalerDescriptor>("MTLFXSpatialScalerDescriptor"); });
}

extern "C" void* _Nullable rasm_metal_fx_temporal_descriptor_create(rasm_metal_error* _Nullable* _Nullable error) noexcept {
    return rasm::metal::boundary(rasm::metal::borrowed(error), [] { return create_descriptor<MTLFXTemporalScalerDescriptor>("MTLFXTemporalScalerDescriptor"); });
}
