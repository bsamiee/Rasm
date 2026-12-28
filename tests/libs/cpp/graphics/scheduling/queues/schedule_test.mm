#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <cstdint>
#include <span>
#include <string>

#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.hpp"
#include "metal/compute.hpp"
#include "metal/compute_harness.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

@interface TSTSilentQueue : NSObject
@property (nonatomic) NSUInteger committed;
@property (nonatomic, readonly) id<MTLDevice> device;
@end

@implementation TSTSilentQueue

- (id<MTLDevice>)device {
    return MTLCreateSystemDefaultDevice();
}

- (void)commit:(const id<MTL4CommandBuffer> _Nonnull __unsafe_unretained* _Nonnull)__unused buffers count:(NSUInteger)count options:(nonnull MTL4CommitOptions*)__unused options {
    self.committed += count;
}

@end

namespace graphics::scheduling {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a shader library built from other headers than its host is refused and serves no kernel", "[scheduling]") {
    @autoreleasepool {
        const auto device = test::metal::checked(test::metal::default_device());
        const auto moved = GENERATE(0ULL, 1ULL);
        CAPTURE(moved);
        const auto path = test::metal::companion_library().native();
        const scheduling_shaders shaders{.path = path.c_str(), .bytes = nullptr, .size = 0U};
        const auto opened =
            Queue::open(test::metal::checked([device newMTL4CommandQueue]), {.shaders = std::span{&shaders, 1UZ}, .layout = std::stoull(test::metal::companion_layout(), nullptr, 16) ^ moved});
        CHECK(opened.has_value() == (moved == 0U));
        CHECK((opened ? Cause::unsupported : opened.error().cause) == Cause::unsupported);
    }
}

TEST_CASE("work its caller stopped reaches no queue, and a queue that never answers is reported and gets no second command", "[native][scheduling]") {
    @autoreleasepool {
        constexpr std::uint32_t cancelled{1U};
        constexpr scheduling_pace hurried{.command = 0.008F, .share = 0.5F, .timeout = 0.1F};
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const id<NSObject> silenced = silent;
        const auto queue = Queue::open(static_cast<id<MTL4CommandQueue>>(silenced), {});
        REQUIRE(queue.has_value());
        const auto refusal = [&](const Submission& submission) {
            const auto outcome = (*queue)->submit([](Schedule& schedule) { return schedule.run(Command{.touched = {}, .encode = [](id<MTL4ComputeCommandEncoder>) static {}}); }, submission);
            REQUIRE_FALSE(outcome.has_value());
            return outcome.error().cause;
        };
        CHECK(refusal({.cancelled = &cancelled}) == Cause::cancelled);
        CHECK(silent.committed == 0U);
        CHECK(refusal({.pace = hurried}) == Cause::timed_out);
        CHECK(silent.committed == 1U);
        CHECK(refusal({.pace = hurried}) == Cause::interrupted);
        CHECK(silent.committed == 1U);
    }
}

}
