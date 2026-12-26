#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <chrono>
#include <cstdint>
#include <string>
#include <utility>

#include "graphics/scheduling/schedule.hpp"
#include "layouts/current/digest.h"
#include "layouts/moved/digest.h"
#include "metal/compute_harness.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

@interface TSTSilentQueue : NSObject
@property (nonatomic) NSUInteger committed;
@end

@implementation TSTSilentQueue

- (void)commit:(const id<MTL4CommandBuffer> _Nonnull __unsafe_unretained* _Nonnull)__unused buffers count:(NSUInteger)count options:(nonnull MTL4CommitOptions*)__unused options {
    self.committed += count;
}

@end

namespace graphics::scheduling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto held(std::expected<Value, Failure> outcome) -> Value {
    INFO((outcome ? std::string{} : outcome.error().message));
    REQUIRE(outcome.has_value());
    return *std::move(outcome);
}

struct Build {
    NSString* layout;
    std::uint64_t digest{};

    auto library() const -> NSURL* {
        NSURL* const program = NSBundle.mainBundle.executableURL;
        return test::metal::checked(
            test::metal::present([program.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.metallib", program.lastPathComponent, layout]],
                test::metal::Compute_failure::library,
                "a library beside the suite"));
    }
};

auto work(Schedule& schedule) -> std::expected<void, Failure> {
    return schedule.run(Command{.touched = {}, .encode = [](id<MTL4ComputeCommandEncoder>) static {}}).and_then([&] { return schedule.finish(); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a shader library built from headers with a moved field is refused and serves no kernel", "[scheduling]") {
    @autoreleasepool {
        const auto device = test::metal::checked(test::metal::default_device());
        const std::array builds{Build{.layout = @"current", .digest = current_digest}, Build{.layout = @"moved", .digest = moved_digest}};
        const auto host = GENERATE(0UZ, 1UZ);
        const auto shaders = GENERATE(0UZ, 1UZ);
        CAPTURE(host, shaders);
        const auto pipelines = held(Pipelines::open(device, {}, builds[host].digest));
        const auto added = pipelines->add(builds[shaders].library());
        CHECK(added.has_value() == (host == shaders));
        CHECK((added ? Cause::unsupported : added.error().cause) == Cause::unsupported);
        CHECK((pipelines->library("noise_octaves") != nil) == (host == shaders));
    }
}

TEST_CASE("a queue that never answers is reported within its patience and gets no second command", "[scheduling]") {
    @autoreleasepool {
        constexpr scheduling_pace pace{.command = 0.008F, .share = 0.5F, .patience = 0.1F};
        constexpr std::chrono::seconds bound{2};
        const auto device = test::metal::checked(test::metal::default_device());
        const auto machine = held(Pipelines::open(device).and_then([](std::unique_ptr<Pipelines> pipelines) static { return Machine::open(std::move(pipelines)); }));
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const id<NSObject> queue = silent;
        const auto start = std::chrono::steady_clock::now();
        const auto attempt = [&] {
            Schedule schedule{*machine, static_cast<id<MTL4CommandQueue>>(queue), pace};
            return work(schedule);
        };
        const auto first = attempt();
        CHECK(silent.committed == 1U);
        const auto second = attempt();
        CHECK(silent.committed == 1U);
        REQUIRE_FALSE(first.has_value());
        REQUIRE_FALSE(second.has_value());
        CHECK(first.error().cause == Cause::endless);
        CHECK(second.error().cause == Cause::endless);
        CHECK(std::chrono::steady_clock::now() - start < bound);
    }
}

}
