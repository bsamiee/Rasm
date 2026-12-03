#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <cstddef>
#include <cstdint>

#include "metal/bridge.h"

namespace rasm::metal {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto retain(id _Nullable created, auto& object) noexcept -> RasmMetalStatus {
    if (created == nil) {
        return RasmMetalStatusDeclined;
    }
    object = (__bridge_retained void*)created;
    return RasmMetalStatusDone;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmMetalStatus rasm_metal_ci_context_create(void* device, void* _Nullable* _Nonnull context) noexcept {
    @autoreleasepool {
        return retain([CIContext contextWithMTLDevice:(__bridge id<MTLDevice>)device
                                              options:@{
                                                  kCIContextWorkingColorSpace : [NSNull null],
                                                  kCIContextOutputColorSpace : [NSNull null],
                                                  kCIContextWorkingFormat : @(kCIFormatRGBAf),
                                                  kCIContextCacheIntermediates : @NO,
                                              }],
                      *context);
    }
}

extern "C" RasmMetalStatus rasm_metal_ci_image_from_texture(void* texture, void* _Nullable* _Nonnull image) noexcept {
    @autoreleasepool {
        return retain([CIImage imageWithMTLTexture:(__bridge id<MTLTexture>)texture options:@{kCIImageColorSpace : [NSNull null]}], *image);
    }
}

extern "C" RasmMetalStatus rasm_metal_mps_convolution_create(void* device, uint32_t width, uint32_t height, const float* weights, size_t count, void* _Nullable* _Nonnull kernel) noexcept {
    if (count == 0U || std::uint64_t{width} * height != count) {
        return RasmMetalStatusInvalid;
    }
    @autoreleasepool {
        return retain([[MPSImageConvolution alloc] initWithDevice:(__bridge id<MTLDevice>)device kernelWidth:width kernelHeight:height weights:weights], *kernel);
    }
}

extern "C" RasmMetalStatus rasm_metal_fx_spatial_descriptor_create(void* _Nullable* _Nonnull descriptor) noexcept { return retain([MTLFXSpatialScalerDescriptor new], *descriptor); }

extern "C" RasmMetalStatus rasm_metal_fx_temporal_descriptor_create(void* _Nullable* _Nonnull descriptor) noexcept { return retain([MTLFXTemporalScalerDescriptor new], *descriptor); }

}
