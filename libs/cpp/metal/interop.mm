#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <cstddef>
#include <cstdint>
#include <limits>

#include "metal/bridge.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmMetalStatus rasm_metal_ci_context_create(void* device, void* _Nullable* _Nonnull context) noexcept {
    @autoreleasepool {
        const auto metal_device = (__bridge id<MTLDevice>)device;
        CIContext* const created = [CIContext contextWithMTLDevice:metal_device
                                                           options:@{
                                                               kCIContextWorkingColorSpace : [NSNull null],
                                                               kCIContextOutputColorSpace : [NSNull null],
                                                               kCIContextWorkingFormat : @(kCIFormatRGBAf),
                                                               kCIContextCacheIntermediates : @NO,
                                                           }];
        if (created == nil) {
            return RasmMetalStatusDeclined;
        }
        *context = (__bridge_retained void*)created;
        return RasmMetalStatusDone;
    }
}

extern "C" RasmMetalStatus rasm_metal_ci_image_from_texture(void* texture, void* _Nullable* _Nonnull image) noexcept {
    @autoreleasepool {
        const auto metal_texture = (__bridge id<MTLTexture>)texture;
        CIImage* const created = [CIImage imageWithMTLTexture:metal_texture
                                                      options:@{
                                                          kCIImageColorSpace : [NSNull null],
                                                      }];
        if (created == nil) {
            return RasmMetalStatusDeclined;
        }
        *image = (__bridge_retained void*)created;
        return RasmMetalStatusDone;
    }
}

extern "C" RasmMetalStatus rasm_metal_mps_convolution_create(void* device, uint32_t width, uint32_t height, const float* weights, size_t count, void* _Nullable* _Nonnull kernel) noexcept {
    if (width == 0U || height == 0U || static_cast<std::size_t>(width) > std::numeric_limits<std::size_t>::max() / static_cast<std::size_t>(height)
        || static_cast<std::size_t>(width) * static_cast<std::size_t>(height) != count) {
        return RasmMetalStatusInvalid;
    }
    @autoreleasepool {
        const auto metal_device = (__bridge id<MTLDevice>)device;
        MPSImageConvolution* const created = [[MPSImageConvolution alloc] initWithDevice:metal_device
                                                                             kernelWidth:static_cast<NSUInteger>(width)
                                                                            kernelHeight:static_cast<NSUInteger>(height)
                                                                                 weights:weights];
        if (created == nil) {
            return RasmMetalStatusDeclined;
        }
        *kernel = (__bridge_retained void*)created;
        return RasmMetalStatusDone;
    }
}

extern "C" RasmMetalStatus rasm_metal_fx_spatial_descriptor_create(void* _Nullable* _Nonnull descriptor) noexcept {
    @autoreleasepool {
        MTLFXSpatialScalerDescriptor* const created = [MTLFXSpatialScalerDescriptor new];
        if (created == nil) {
            return RasmMetalStatusDeclined;
        }
        *descriptor = (__bridge_retained void*)created;
        return RasmMetalStatusDone;
    }
}

extern "C" RasmMetalStatus rasm_metal_fx_temporal_descriptor_create(void* _Nullable* _Nonnull descriptor) noexcept {
    @autoreleasepool {
        MTLFXTemporalScalerDescriptor* const created = [MTLFXTemporalScalerDescriptor new];
        if (created == nil) {
            return RasmMetalStatusDeclined;
        }
        *descriptor = (__bridge_retained void*)created;
        return RasmMetalStatusDone;
    }
}
