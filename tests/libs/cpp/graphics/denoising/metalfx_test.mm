#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/NSString.h>
#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <expected>
#include <memory>

#include "catch2/string_makers.hpp"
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
        const rasm_metal_error previous{.message = "previous error"};
        const rasm_metal_error* error = &previous;
        const void* raw = nullptr;
        @autoreleasepool {
            raw = create(&error);
        }
        const std::unique_ptr<const rasm_metal_error, decltype(&rasm_metal_error_destroy)> returned{error == &previous ? nullptr : error, rasm_metal_error_destroy};
        NSObject* const descriptor __attribute__((objc_precise_lifetime)) = (__bridge_transfer NSObject*)raw;
        REQUIRE(error == nullptr);
        REQUIRE(descriptor != nil);
        REQUIRE([descriptor isKindOfClass:descriptor_class]);
        observed = descriptor;
    }
    const NSObject* remaining = observed;
    CHECK(remaining == nil);
}

TEST_CASE("Metal boundary clears a dirty error slot before invoking successful work", "[unit][metal][interop]") {
    using graphics::denoising::borrowed;
    using graphics::denoising::boundary;
    using graphics::denoising::Failure;

    const rasm_metal_error previous{.message = "previous error"};
    const rasm_metal_error* error = &previous;
    const auto status =
        boundary(borrowed(&error), [&] -> std::expected<void, Failure> { return error == nullptr ? std::expected<void, Failure>{} : std::unexpected{Failure{.status = rasm_metal_status_invalid}}; });
    const std::unique_ptr<const rasm_metal_error, decltype(&rasm_metal_error_destroy)> returned{error == &previous ? nullptr : error, rasm_metal_error_destroy};

    REQUIRE(status.has_value());
    CHECK(error == nullptr);
}
