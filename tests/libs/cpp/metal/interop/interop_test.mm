#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>
#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <expected>
#include <memory>
#include <string_view>

#include "catch2/string_makers.hpp"
#include "metal/bridge.h"
#include "metal/error.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Owned_error = std::unique_ptr<rasm_metal_error, decltype([](rasm_metal_error* error) static noexcept { rasm_metal_error_destroy(error); })>;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

TEST_CASE("MetalFX descriptor creation transfers exactly one owned reference to the caller", "[abi][metal][interop]") {
    const auto [create, descriptor_class] = GENERATE(table<decltype(&rasm_metal_fx_spatial_descriptor_create), Class>({
        {rasm_metal_fx_spatial_descriptor_create, [MTLFXSpatialScalerDescriptor class]},
        {rasm_metal_fx_temporal_descriptor_create, [MTLFXTemporalScalerDescriptor class]},
    }));
    CAPTURE(NSStringFromClass(descriptor_class).UTF8String);
    __weak NSObject* observed = nil;
    @autoreleasepool {
        rasm_metal_error previous{.message = "previous error"};
        rasm_metal_error* error = &previous;
        void* const raw = [&] {
            @autoreleasepool {
                return create(&error);
            }
        }();
        const Owned_error returned{error == &previous ? nullptr : error};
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
    using namespace rasm::metal;

    rasm_metal_error previous{.message = "previous error"};
    rasm_metal_error* error = &previous;
    const auto status = boundary(borrowed(&error), [&] -> std::expected<void, Metal_failure> {
        return error == nullptr ? std::expected<void, Metal_failure>{} : std::unexpected{Metal_failure{.status = rasm_metal_status_invalid}};
    });
    const Owned_error returned{error == &previous ? nullptr : error};

    REQUIRE(status == rasm_metal_status_done);
    CHECK(error == nullptr);
}

TEST_CASE("Metal pointer boundary contains Objective-C exceptions and returns no object", "[unit][metal][interop]") {
    using namespace rasm::metal;

    @autoreleasepool {
        const auto [reason, message] = GENERATE(table<NSString*, std::string_view>({
            {@"Cannot allocate descriptor", "Cannot allocate descriptor"},
            {nil, "RasmInteropException"},
        }));
        CAPTURE(message);
        rasm_metal_error previous{.message = "previous error"};
        rasm_metal_error* error = &previous;
        const auto descriptor =
            boundary(borrowed(&error), [reason]->std::expected<void* _Nullable, Metal_failure> { @throw [NSException exceptionWithName:@"RasmInteropException" reason:reason userInfo:nil]; });
        const Owned_error returned{error == &previous ? nullptr : error};

        REQUIRE(descriptor == nullptr);
        REQUIRE(returned != nullptr);
        const char* const diagnostic = rasm_metal_error_message_read(returned.get());
        REQUIRE(diagnostic != nullptr);
        CHECK(std::string_view{diagnostic} == message);
    }
}
