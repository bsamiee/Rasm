#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <cstdint>

#include "metal/bridge.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" void* _Nullable rasm_metal_mps_convolution_create(void* device, uint32_t width, uint32_t height, const float* weights) noexcept {
    @autoreleasepool {
        return (__bridge_retained void*)[[MPSImageConvolution alloc] initWithDevice:(__bridge id<MTLDevice>)device kernelWidth:width kernelHeight:height weights:weights];
    }
}

extern "C" void* _Nullable rasm_metal_fx_spatial_descriptor_create() noexcept { return (__bridge_retained void*)[MTLFXSpatialScalerDescriptor new]; }

extern "C" void* _Nullable rasm_metal_fx_temporal_descriptor_create() noexcept { return (__bridge_retained void*)[MTLFXTemporalScalerDescriptor new]; }
