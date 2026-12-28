#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <chrono>
#include <expected>
#include <memory>
#include <string>
#include <utility>

#include "graphics/scheduling/schedule.hpp"
#include "metal/compute.hpp"
#include "metal/compute_harness.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

@interface TSTSilentQueue : NSObject
@property (nonatomic) NSUInteger committed;
@end

@implementation TSTSilentQueue

- (void)commit:(const id<MTL4CommandBuffer> _Nonnull __unsafe_unretained* _Nonnull)__unused buffers count:(NSUInteger)count options:(nonnull MTL4CommitOptions*)__unused options {
    self.committed += count;
}

- (void)signalEvent:(nonnull id<MTLEvent>)__unused event value:(uint64_t)__unused value {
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

auto work(Schedule& schedule) -> std::expected<void, Failure> {
    return schedule.run(Command{.touched = {}, .encode = [](id<MTL4ComputeCommandEncoder>) static {}}).and_then([&] { return schedule.finish(); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a shader library built from other headers than its host is refused and serves no kernel", "[scheduling]") {
    @autoreleasepool {
        const auto device = test::metal::checked(test::metal::default_device());
        const auto moved = GENERATE(0ULL, 1ULL);
        CAPTURE(moved);
        const auto pipelines = held(Pipelines::open(device, {}, std::stoull(test::metal::companion_layout(), nullptr, 16) ^ moved));
        const auto added = pipelines->add([NSURL fileURLWithPath:test::metal::ns_string(test::metal::companion_library().native())]);
        CHECK(added.has_value() == (moved == 0U));
        CHECK((added ? Cause::unsupported : added.error().cause) == Cause::unsupported);
        CHECK((pipelines->library("scheduling_groups") != nil) == (moved == 0U));
    }
}

TEST_CASE("one slow command leaves its kernel usable once it runs fast again", "[scheduling]") {
    constexpr auto work = 1.0e6;
    constexpr auto budget = 0.008;
    const auto slow = Cost{}.observed(work, 0.002).observed(work, 0.02);
    const auto recovered = slow.observed(work, 0.002).observed(work, 0.002).observed(work, 0.002).observed(work, 0.002);
    CHECK(slow.estimate(work) > budget);
    CHECK(recovered.estimate(work) < budget);
    CHECK(recovered.permits(work, budget));
}

TEST_CASE("a new setting of a kernel predicts what its neighbor took and starts in small parts", "[scheduling]") {
    constexpr auto work = 1.0e6;
    constexpr auto budget = 0.008;
    const auto neighbor = Cost{}.observed(work, 0.004);
    const auto fresh = Timing{neighbor}.read();
    CHECK(fresh.estimate(work) <= neighbor.estimate(work));
    CHECK_FALSE(fresh.permits(work, budget));
    CHECK(fresh.permits(work / 8.0, budget));
}

TEST_CASE("a time taken on scratch leaves room to spare, yields to a dearer neighbor and goes with the first real run", "[scheduling]") {
    constexpr auto work = 1.0e6;
    constexpr auto tried = 0.0005;
    constexpr auto real = 0.003;
    const auto [neighbor, expected] = GENERATE(table<double, double>({{0.0001, 4.0 * tried}, {0.006, 0.006}}));
    CAPTURE(neighbor);
    Timing timing{Cost{}.observed(work, neighbor)};
    timing.update(true, [](const Cost& prior) static { return prior.observed(work, tried); });
    CHECK_THAT(timing.read().estimate(work), Catch::Matchers::WithinRel(expected));
    CHECK_FALSE(timing.measured().known());
    timing.update(false, [](const Cost& prior) static { return prior.observed(work, real); });
    CHECK_THAT(timing.read().estimate(work), Catch::Matchers::WithinRel(real));
}

TEST_CASE("work its caller stopped reaches no queue", "[scheduling]") {
    @autoreleasepool {
        constexpr std::uint32_t cancelled{1U};
        const auto device = test::metal::checked(test::metal::default_device());
        const auto machine = held(Pipelines::open(device).and_then([](std::unique_ptr<Pipelines> pipelines) static { return Machine::open(std::move(pipelines)); }));
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const id<NSObject> queue = silent;
        Schedule schedule{*machine, static_cast<id<MTL4CommandQueue>>(queue), scheduling_pace_shared, nil, {.cancelled = &cancelled}};
        const auto stopped = work(schedule);
        REQUIRE_FALSE(stopped.has_value());
        CHECK(stopped.error().cause == Cause::cancelled);
        CHECK(silent.committed == 0U);
    }
}

TEST_CASE("a queue that never answers is reported within its patience and gets no second command", "[native][scheduling]") {
    @autoreleasepool {
        constexpr scheduling_pace pace{.command = 0.008F, .share = 0.5F, .timeout = 0.1F};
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
        CHECK(first.error().cause == Cause::timed_out);
        CHECK(second.error().cause == Cause::timed_out);
        CHECK(std::chrono::steady_clock::now() - start < bound);
    }
}

}
