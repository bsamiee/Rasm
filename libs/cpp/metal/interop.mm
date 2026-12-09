#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <cstdint>

#include "metal/bridge.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto constructed(const auto& create) noexcept -> id _Nullable {
    try {
        return create();
    } catch (...) {
        return nil;
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" void* _Nullable rasm_metal_mps_convolution_create(void* device, uint32_t width, uint32_t height, const float* weights) noexcept {
    if (width % 2U == 0U || height % 2U == 0U) {
        return nullptr;
    }
    @autoreleasepool {
        const auto metal_device = (__bridge id<MTLDevice>)device;
        if (!MPSSupportsMTLDevice(metal_device)) {
            return nullptr;
        }
        return (__bridge_retained void*)constructed([&] { return [[MPSImageConvolution alloc] initWithDevice:metal_device kernelWidth:width kernelHeight:height weights:weights]; });
    }
}

extern "C" void* _Nullable rasm_metal_fx_spatial_descriptor_create() noexcept {
    @autoreleasepool {
        return (__bridge_retained void*)constructed([] { return [MTLFXSpatialScalerDescriptor new]; });
    }
}

extern "C" void* _Nullable rasm_metal_fx_temporal_descriptor_create() noexcept {
    @autoreleasepool {
        return (__bridge_retained void*)constructed([] { return [MTLFXTemporalScalerDescriptor new]; });
    }
}
