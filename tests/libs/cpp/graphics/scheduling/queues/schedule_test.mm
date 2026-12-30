#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <format>
#include <span>
#include <string_view>
#include <utility>

#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "layouts/current/digest.h"
#include "layouts/moved/digest.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

@interface TSTSilentQueue : NSObject
@property (nonatomic) NSUInteger committed;
@property (nonatomic, readonly, nullable) id<MTLDevice> device;
@end

@implementation TSTSilentQueue

- (nullable id<MTLDevice>)device {
    return MTLCreateSystemDefaultDevice();
}

- (void)commit:(const id<MTL4CommandBuffer> _Nonnull __unsafe_unretained* _Nonnull)__unused buffers count:(NSUInteger)count options:(MTL4CommitOptions*)__unused options {
    self.committed += count;
}

@end

namespace graphics::scheduling {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a shader library built from headers with a moved field is refused and serves no kernel", "[scheduling]") {
    @autoreleasepool {
        constexpr auto layouts = std::to_array<std::pair<std::string_view, std::uint64_t>>({{"current", current_digest}, {"moved", moved_digest}});
        const auto [host, digest] = GENERATE_COPY(from_range(layouts));
        const auto shaders = GENERATE_COPY(from_range(layouts)).first;
        CAPTURE(host, shaders);
        const auto path = std::format("{}-{}.metallib", text(NSBundle.mainBundle.executablePath), shaders);
        const scheduling_shaders built{.path = path.c_str()};
        const id<MTL4CommandQueue> commands = [MTLCreateSystemDefaultDevice() newMTL4CommandQueue];
        REQUIRE(commands != nil);
        const auto opened = Queue::open(commands, {.shaders = std::span{&built, 1UZ}, .layout = digest});
        CHECK(opened.has_value() == (host == shaders));
        CHECK((opened.has_value() || opened.error().cause == Cause::unsupported));
    }
}

TEST_CASE("a queue that never answers is reported within its patience and gets no second command", "[native][scheduling]") {
    @autoreleasepool {
        constexpr scheduling_pace hurried{.command = 0.008F, .share = 0.5F, .timeout = 0.1F};
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const auto queue = Queue::open(static_cast<id>(silent), {});
        REQUIRE(queue.has_value());
        const auto start = std::chrono::steady_clock::now();
        std::ranges::for_each(std::array{Cause::timed_out, Cause::interrupted}, [&](Cause refusal) {
            const auto outcome = (*queue)->submit([](Schedule& schedule) static { return schedule.run(Command{.encode = [](id<MTL4ComputeCommandEncoder>) static {}}); }, {.pace = hurried});
            REQUIRE_FALSE(outcome.has_value());
            CHECK(outcome.error().cause == refusal);
            CHECK(silent.committed == 1U);
        });
        CHECK(std::chrono::steady_clock::now() - start < std::chrono::seconds{2});
    }
}

}

#pragma clang assume_nonnull end
