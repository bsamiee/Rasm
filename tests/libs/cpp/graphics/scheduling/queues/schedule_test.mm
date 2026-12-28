#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <expected>
#include <ranges>
#include <span>
#include <string>
#include <utility>

#include "graphics/scheduling/pipelines.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/timing.h"
#include "graphics/scheduling/timing.hpp"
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

auto work(const Queue& queue, const Submission& submission) -> std::expected<void, Failure> {
    return queue.submit([](Schedule& schedule) { return schedule.run(Command{.touched = {}, .encode = [](id<MTL4ComputeCommandEncoder>) static {}}); }, submission);
}

}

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

TEST_CASE("one slow command leaves its kernel usable once it runs fast again", "[scheduling]") {
    constexpr auto work = 1.0e6;
    constexpr auto budget = 0.008;
    const auto taking = [](double seconds) static { return [=](const scheduling_cost& prior, std::size_t) { return scheduling_cost_observe(prior, work, seconds); }; };
    const auto slow = taking(0.02)(taking(0.002)({}, 0UZ), 0UZ);
    const auto recovered = std::ranges::fold_left(std::views::indices(4UZ), slow, taking(0.002));
    CHECK(scheduling_cost_estimate(slow, work) > budget);
    CHECK(scheduling_cost_estimate(recovered, work) < budget);
    CHECK(scheduling_cost_permits(recovered, work, budget) != 0U);
}

TEST_CASE("a new setting of a kernel predicts what its neighbor took and starts in small parts", "[scheduling]") {
    constexpr auto work = 1.0e6;
    constexpr auto budget = 0.008;
    const auto neighbor = scheduling_cost_observe({}, work, 0.004);
    const auto fresh = Timing{neighbor}.read();
    CHECK(scheduling_cost_estimate(fresh, work) <= scheduling_cost_estimate(neighbor, work));
    CHECK(scheduling_cost_permits(fresh, work, budget) == 0U);
    CHECK(scheduling_cost_permits(fresh, work / 8.0, budget) != 0U);
}

TEST_CASE("a time taken on scratch leaves room to spare, yields to a dearer neighbor and goes with the first real run", "[scheduling]") {
    constexpr auto work = 1.0e6;
    constexpr auto tried = 0.0005;
    constexpr auto real = 0.003;
    const auto [neighbor, expected] = GENERATE(table<double, double>({{0.0001, 4.0 * tried}, {0.006, 0.006}}));
    CAPTURE(neighbor);
    Timing timing{scheduling_cost_observe({}, work, neighbor)};
    timing.update(true, [](const scheduling_cost& prior) static { return scheduling_cost_observe(prior, work, tried); });
    CHECK_THAT(scheduling_cost_estimate(timing.read(), work), Catch::Matchers::WithinRel(expected));
    CHECK_FALSE(known(timing.measured()));
    timing.update(false, [](const scheduling_cost& prior) static { return scheduling_cost_observe(prior, work, real); });
    CHECK_THAT(scheduling_cost_estimate(timing.read(), work), Catch::Matchers::WithinRel(real));
}

TEST_CASE("work its caller stopped reaches no queue", "[scheduling]") {
    @autoreleasepool {
        constexpr std::uint32_t cancelled{1U};
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const id<NSObject> silenced = silent;
        const auto queue = held(Queue::open(static_cast<id<MTL4CommandQueue>>(silenced), {}));
        const auto stopped = work(*queue, {.cancelled = &cancelled});
        REQUIRE_FALSE(stopped.has_value());
        CHECK(stopped.error().cause == Cause::cancelled);
        CHECK(silent.committed == 0U);
    }
}

TEST_CASE("a queue that never answers is reported within its patience and gets no second command", "[native][scheduling]") {
    @autoreleasepool {
        constexpr scheduling_pace pace{.command = 0.008F, .share = 0.5F, .timeout = 0.1F};
        constexpr std::chrono::seconds bound{2};
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const id<NSObject> silenced = silent;
        const auto queue = held(Queue::open(static_cast<id<MTL4CommandQueue>>(silenced), {}));
        const auto start = std::chrono::steady_clock::now();
        const auto attempt = [&] { return work(*queue, {.pace = pace}); };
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
