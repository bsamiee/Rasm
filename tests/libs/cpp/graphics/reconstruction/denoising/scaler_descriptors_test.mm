#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/NSObject.h>
#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#import <objc/runtime.h>

#include <memory>
#include <utility>

#include "graphics/reconstruction/denoising/denoiser.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("MetalFX descriptor creation transfers exactly one owned reference to the caller", "[abi][metal][interop]") {
    const auto [create, descriptor_class] = GENERATE(table<decltype(&metal_fx_spatial_descriptor_create), Class>(
        {{metal_fx_spatial_descriptor_create, [MTLFXSpatialScalerDescriptor class]}, {metal_fx_temporal_descriptor_create, [MTLFXTemporalScalerDescriptor class]}}));
    CAPTURE(class_getName(descriptor_class));
    __weak NSObject* observed = nil;
    @autoreleasepool {
        std::unique_ptr<const metal_error, std::constant_wrapper<metal_error_destroy>> error;
        void* retained = nullptr;
        @autoreleasepool {
            REQUIRE(create(&retained, std::out_ptr(error)) == metal_status_done);
        }
        NSObject* const descriptor __attribute__((objc_precise_lifetime)) = (__bridge_transfer NSObject*)retained;
        INFO(metal_error_message_read(error.get()));
        REQUIRE(error == nullptr);
        REQUIRE(descriptor != nil);
        REQUIRE([descriptor isKindOfClass:descriptor_class]);
        observed = descriptor;
    }
    const NSObject* remaining = observed;
    CHECK(remaining == nil);
}
