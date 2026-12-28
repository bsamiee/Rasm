#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#import <objc/runtime.h>

#include <array>
#include <cstdint>
#include <span>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::RangeEquals;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr scheduling_sum four{.capacity = 4U};
constexpr std::array<std::uint32_t, 8> counted{1U, 2U, 3U, 4U};
constexpr std::array<std::uint32_t, 5> summed_twice{0U, 0U, 1U, 4U, 10U};

enum class Route : std::uint8_t { run, metal_4, metal_3 };

struct Stage : test::metal::Operation_stage {
    Stage()
        : Operation_stage{1U, 1U} {}

    auto recorded(std::span<const graphics_operation> operations) const -> scheduling_status {
        const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const id<MTLSharedEvent> ended = [device newSharedEvent];
        [commands beginCommandBufferWithAllocator:allocator];
        scheduling_commands lent{.current = commands};
        void* retained = nullptr;
        const auto status = graphics_session_record(session.get(), operations.data(), operations.size(), &lent, &retained, nullptr);
        const id held = (__bridge_transfer id)retained;
        [commands endCommandBuffer];
        [queue commit:&commands count:1U];
        [queue signalEvent:ended value:1U];
        CHECK([ended waitUntilSignaledValue:1U timeoutMS:5000U]);
        CHECK(held != nil);
        return status;
    }

    auto recorded_before(std::span<const graphics_operation> operations) const -> scheduling_status {
        const id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
        scheduling_commands lent{.current = commands};
        const auto status = graphics_session_record(session.get(), operations.data(), operations.size(), &lent, nullptr, nullptr);
        [commands commit];
        [commands waitUntilCompleted];
        return status;
    }

    auto perform(Route route, std::span<const graphics_operation> operations) const -> scheduling_status {
        switch (route) {
        case Route::run:
            return graphics_session_run(session.get(), operations.data(), operations.size(), nullptr, nullptr);
        case Route::metal_4:
            return recorded(operations);
        case Route::metal_3:
            return recorded_before(operations);
        }
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("one operation reads what another of the same call made, however the call reaches the GPU", "[session]") {
    @autoreleasepool {
        const auto route = GENERATE(Route::run, Route::metal_4, Route::metal_3);
        CAPTURE(route);
        const Stage stage{};
        const auto values = stage.buffer(counted);
        const auto sums = stage.buffer(std::array<std::uint32_t, 8>{});
        const scheduling_request request{.held = 1ULL << scheduling_sum_role_values};
        std::array<graphics_resource, 3> first{};
        first[scheduling_sum_role_values].object = values;
        first[scheduling_sum_role_sums].passed = 1U;
        std::array<graphics_resource, 3> second{};
        second[scheduling_sum_role_values].passed = 1U;
        second[scheduling_sum_role_sums].object = sums;
        const std::array operations{
            graphics_operation{.planner = graphics::scheduling::planner_of<scheduling_sum_plan>, .record = &four, .request = request, .resources = first.data(), .resource_count = first.size()},
            graphics_operation{.planner = graphics::scheduling::planner_of<scheduling_sum_plan>, .record = &four, .request = request, .resources = second.data(), .resource_count = second.size()}
        };
        REQUIRE((route == Route::run || graphics_session_prepare(stage.session.get(), operations.data(), operations.size(), nullptr, nullptr) == scheduling_status_done));
        REQUIRE(stage.perform(route, operations) == scheduling_status_done);
        CHECK_THAT((std::span{static_cast<const std::uint32_t*>(sums.contents), summed_twice.size()}), RangeEquals(summed_twice));
    }
}

TEST_CASE("a Metal 3 buffer its host never commits is freed with all that was written into it", "[session]") {
    const Stage stage{};
    __weak NSObject* held = nil;
    @autoreleasepool {
        const auto values = stage.buffer(counted);
        const auto sums = stage.buffer(std::array<std::uint32_t, 8>{});
        std::array<graphics_resource, 3> resources{};
        resources[scheduling_sum_role_values].object = values;
        resources[scheduling_sum_role_sums].object = sums;
        const graphics_operation operation{
            .planner = graphics::scheduling::planner_of<scheduling_sum_plan>,
            .record = &four,
            .request = {.held = 1ULL << scheduling_sum_role_values},
            .resources = resources.data(),
            .resource_count = resources.size()
        };
        REQUIRE(graphics_session_prepare(stage.session.get(), &operation, 1U, nullptr, nullptr) == scheduling_status_done);
        const id<MTLCommandBuffer> commands = [[stage.device newCommandQueue] commandBuffer];
        NSObject* const owned = [NSObject new];
        objc_setAssociatedObject(commands, &four, owned, OBJC_ASSOCIATION_RETAIN);
        held = owned;
        scheduling_commands lent{.current = commands};
        REQUIRE(graphics_session_record(stage.session.get(), &operation, 1U, &lent, nullptr, nullptr) == scheduling_status_done);
        CHECK(held != nil);
    }
    CHECK(held == nil);
}

TEST_CASE("a refusal names the operation of the call and the limits of the control it refuses", "[session]") {
    @autoreleasepool {
        const Stage stage{};
        const scheduling_sort backwards{.capacity = 4U, .first = 8U, .last = 4U};
        const std::array operations{
            graphics_operation{.planner = graphics::scheduling::planner_of<scheduling_sum_plan>, .record = &four, .request = {.held = 1ULL << scheduling_sum_role_values}},
            graphics_operation{.planner = graphics::scheduling::planner_of<scheduling_sort_plan>, .record = &backwards}
        };
        void* reported = nullptr;
        double seconds{};
        const auto status = graphics_session_prepare(stage.session.get(), operations.data(), operations.size(), &seconds, &reported);
        const auto fault = graphics_error_read(reported);
        NSError* const error = (__bridge_transfer NSError*)reported;
        CHECK(status == scheduling_status_invalid);
        CHECK(error.code == NSInteger{scheduling_status_invalid});
        CHECK([error.localizedFailureReason isEqualToString:@"last"]);
        CHECK(fault.operation == 2U);
        CHECK(fault.limited == 1U);
        CHECK(fault.least == 9.0);
        CHECK(fault.most == 32.0);
    }
}
