#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <chrono>
#include <cstdint>
#include <format>
#include <span>
#include <string>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.hpp"
#include "layouts/current/digest.h"
#include "layouts/moved/digest.h"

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

TEST_CASE("a shader library built from headers with a moved field is refused and serves no kernel", "[scheduling]") {
    @autoreleasepool {
        struct Build {
            const char* layout;
            std::uint64_t digest;
        };

        const std::array builds{Build{.layout = "current", .digest = current_digest}, Build{.layout = "moved", .digest = moved_digest}};
        const auto host = GENERATE(0UZ, 1UZ);
        const auto shaders = GENERATE(0UZ, 1UZ);
        CAPTURE(host, shaders);
        const auto path = std::format("{}-{}.metallib", text(NSBundle.mainBundle.executablePath), builds[shaders].layout);
        const scheduling_shaders built{.path = path.c_str(), .bytes = nullptr, .size = 0U};
        const auto commands = required([MTLCreateSystemDefaultDevice() newMTL4CommandQueue], "Metal command queue");
        REQUIRE(commands.has_value());
        const auto opened = Queue::open(*commands, {.shaders = std::span{&built, 1UZ}, .layout = builds[host].digest});
        CHECK(opened.has_value() == (host == shaders));
        CHECK((opened ? Cause::unsupported : opened.error().cause) == Cause::unsupported);
    }
}

TEST_CASE("a queue that never answers is reported within its patience and gets no second command", "[native][scheduling]") {
    @autoreleasepool {
        constexpr scheduling_pace hurried{.command = 0.008F, .share = 0.5F, .timeout = 0.1F};
        constexpr std::chrono::seconds bound{2};
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const id<NSObject> silenced = silent;
        const auto queue = Queue::open(static_cast<id<MTL4CommandQueue>>(silenced), {});
        REQUIRE(queue.has_value());
        const auto refusal = [&] {
            const auto outcome = (*queue)->submit([](Schedule& schedule) { return schedule.run(Command{.touched = {}, .encode = [](id<MTL4ComputeCommandEncoder>) static {}}); }, {.pace = hurried});
            REQUIRE_FALSE(outcome.has_value());
            return outcome.error().cause;
        };
        const auto start = std::chrono::steady_clock::now();
        CHECK(refusal() == Cause::timed_out);
        CHECK(silent.committed == 1U);
        CHECK(refusal() == Cause::interrupted);
        CHECK(silent.committed == 1U);
        CHECK(std::chrono::steady_clock::now() - start < bound);
    }
}

}
