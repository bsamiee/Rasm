#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/NSString.h>
#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <memory>

#include "graphics/denoising/denoiser.h"
#include "graphics/denoising/errors.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

TEST_CASE("MetalFX descriptor creation transfers exactly one owned reference to the caller", "[abi][metal][interop]") {
    const auto [create, descriptor_class] = GENERATE(table<decltype(&rasm_metal_fx_spatial_descriptor_create), Class>({
        {rasm_metal_fx_spatial_descriptor_create, [MTLFXSpatialScalerDescriptor class]},
        {rasm_metal_fx_temporal_descriptor_create, [MTLFXTemporalScalerDescriptor class]},
    }));
    CAPTURE(NSStringFromClass(descriptor_class).UTF8String);
    __weak NSObject* observed = nil;
    @autoreleasepool {
        const rasm_metal_error stale{.message = "stale", .owned = false};
        const rasm_metal_error* error = &stale;
        const void* raw = nullptr;
        @autoreleasepool {
            raw = create(&error);
        }
        const std::unique_ptr<const rasm_metal_error, decltype(&rasm_metal_error_destroy)> returned{error, rasm_metal_error_destroy};
        NSObject* const descriptor __attribute__((objc_precise_lifetime)) = (__bridge_transfer NSObject*)raw;
        REQUIRE(error == nullptr);
        REQUIRE(descriptor != nil);
        REQUIRE([descriptor isKindOfClass:descriptor_class]);
        observed = descriptor;
    }
    const NSObject* remaining = observed;
    CHECK(remaining == nil);
}
