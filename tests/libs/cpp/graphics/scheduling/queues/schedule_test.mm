#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <format>
#include <new>
#include <optional>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include "data/outcomes/overloaded.hxx"
#include "graphics/scheduling/encoding.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "layouts/current/digest.h"
#include "layouts/moved/digest.h"
#include "metal/buffer.hxx"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::scheduling {

namespace {

struct Tile_row {
    std::size_t x;
    std::size_t y;
    std::size_t z;
    std::size_t width;
    std::size_t offset;

    friend auto operator==(const Tile_row&, const Tile_row&) -> bool = default;
};

}

}

// --- [FIXTURES] ------------------------------------------------------------------------

@interface TSTCyclicError : NSError
@property (nonatomic, weak, nullable) NSError* cause;
@end

@implementation TSTCyclicError

- (NSArray<NSError*>*)underlyingErrors {
    NSError* const cause = self.cause;
    return @[ cause == nil ? self : cause ];
}

@end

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

// --- [TESTS] ---------------------------------------------------------------------------

namespace graphics::scheduling {

// --- [ERRORS]

TEST_CASE("the worst report of the GPU decides what a failure was, read in the domain it came from", "[scheduling]") {
    @autoreleasepool {
        constexpr auto driver = [](NSInteger code) static { return [NSError errorWithDomain:@"IOGPUCommandQueueErrorDomain" code:code userInfo:nil]; };
        constexpr auto command = [](NSInteger code) static { return [NSError errorWithDomain:MTLCommandBufferErrorDomain code:code userInfo:nil]; };
        constexpr auto queue = [](NSInteger code) static { return [NSError errorWithDomain:MTL4CommandQueueErrorDomain code:code userInfo:nil]; };
        constexpr auto timeout = [](NSArray<NSError*>* causes) static {
            return [NSError errorWithDomain:MTL4CommandQueueErrorDomain code:MTL4CommandQueueErrorTimeout userInfo:@{NSMultipleUnderlyingErrorsKey : causes}];
        };
        NSError* const file = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:nil];
        NSError* const displaced = timeout(@[ file, driver(5) ]);
        const std::array<std::pair<NSError* _Nullable, std::optional<Fault>>, 11> reports{
            {{nil, {}},
                {file, {}},
                {command(2), Fault::timeout},
                {queue(2), Fault::submissions_refused},
                {command(3), Fault::invalid_access},
                {queue(3), Fault::out_of_memory},
                {timeout(@[ driver(5), driver(0x10A), driver(3) ]), Fault::timeout},
                {timeout(@[ driver(8) ]), Fault::out_of_memory},
                {timeout(@[ driver(5), driver(8), queue(MTL4CommandQueueErrorNotPermitted) ]), Fault::submissions_refused},
                {timeout(@[ command(-1), driver(5) ]), Fault::unknown},
                {displaced, Fault::discarded}}
        };
        std::ranges::for_each(reports, [](const auto& report) static {
            const auto& [error, fault] = report;
            CAPTURE(error.description.UTF8String);
            CHECK(fault_of(error) == fault);
        });

        const auto interrupted = failure(displaced, "command");
        CHECK(interrupted.error().cause == Cause::interrupted);
        CHECK(error_of(interrupted.error()).userInfo[NSUnderlyingErrorKey] == displaced);
        CHECK(failure(timeout(@[ driver(11) ]), "command", Cause::interrupted).error().cause == Cause::failed);
        CHECK(failure(file, "image", Cause::missing).error().cause == Cause::missing);
    }
}

TEST_CASE("errors that name each other as causes are each read once along every path", "[scheduling]") {
    @autoreleasepool {
        TSTCyclicError* const first = [[TSTCyclicError alloc] initWithDomain:MTL4CommandQueueErrorDomain code:MTL4CommandQueueErrorTimeout userInfo:nil];
        TSTCyclicError* const second = [[TSTCyclicError alloc] initWithDomain:@"IOGPUCommandQueueErrorDomain" code:5 userInfo:nil];
        CHECK(fault_of(first) == Fault::timeout);
        first.cause = second;
        second.cause = first;
        CHECK(fault_of(first) == Fault::discarded);
        CHECK(fault_of(second) == Fault::timeout);
        NSError* const both = [NSError errorWithDomain:MTL4CommandQueueErrorDomain
                                                  code:MTL4CommandQueueErrorAccessRevoked
                                              userInfo:@{
                                                  NSUnderlyingErrorKey : first,
                                                  NSMultipleUnderlyingErrorsKey : @[ second ]
                                              }];
        CHECK(fault_of(both) == Fault::timeout);
    }
}

// --- [TILES]

TEST_CASE("boxes of texels are covered by disjoint rows of whole tiles, numbered as they lie", "[scheduling]") {
    constexpr std::array boxes{
        scheduling_region{.origin = {5U, 0U, 0U}, .extent = {4U, 1U, 1U}},
        scheduling_region{.origin = {0U, 0U, 0U}, .extent = {5U, 1U, 1U}},
        scheduling_region{.origin = {8U, 1U, 0U}, .extent = {4U, 1U, 1U}},
        scheduling_region{.origin = {0U, 0U, 0U}, .extent = {0U, 1U, 1U}}
    };
    constexpr auto keep = [](void* context, std::size_t x, std::size_t y, std::size_t z, std::size_t width, std::size_t offset) static {
        static_cast<std::vector<Tile_row>*>(context)->push_back({.x = x, .y = y, .z = z, .width = width, .offset = offset});
    };
    std::vector<Tile_row> rows{};
    CHECK(scheduling_tiles(boxes.data(), boxes.size(), 4UZ, 1UZ, 1UZ, keep, &rows) == 4UZ);
    CHECK(rows == std::vector<Tile_row>{{.x = 0, .y = 0, .z = 0, .width = 3, .offset = 0}, {.x = 2, .y = 1, .z = 0, .width = 1, .offset = 3}});

    rows.clear();
    CHECK(scheduling_tiles(nullptr, 0UZ, 4UZ, 1UZ, 1UZ, keep, &rows) == 0UZ);
    CHECK(rows.empty());

    constexpr auto exhausted = [](void* context, std::size_t x, std::size_t y, std::size_t z, std::size_t width, std::size_t offset) static {
        auto& written = *static_cast<std::vector<Tile_row>*>(context);
        written.empty() ? written.push_back({.x = x, .y = y, .z = z, .width = width, .offset = offset}) : throw std::bad_alloc{};
    };
    CHECK(scheduling_tiles(boxes.data(), boxes.size(), 4UZ, 1UZ, 1UZ, exhausted, &rows) == 0UZ);
    CHECK(rows.size() == 1UZ);
}

// --- [LIBRARIES]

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
        const auto opened = Queue::open(commands, {.shaders = std::span{&built, 1UZ}, .layout = digest, .validation = shader_validation(NSProcessInfo.processInfo)});
        CHECK(opened.has_value() == (host == shaders));
        CHECK((opened.has_value() || opened.error().cause == Cause::unsupported));
    }
}

// --- [QUEUES]

TEST_CASE("a lent render pass keeps the draw's blend, write mask and available depth state", "[scheduling]") {
    const bool earlier = GENERATE(false, true);
    const bool depth = GENERATE(false, true);
    const bool written = GENERATE(false, true);
    const Raster raster{.vertex = "position", .targets = {{.blend = scheduling_blend_over, .written = written}, {}}, .comparison = scheduling_comparison_less, .deepens = true};
    const Step step = Drawing{.draws = {{.pass = {.kernel = {.name = "shade", .raster = raster}}}}};
    const scheduling_attachments pass{
        .color_formats = {MTLPixelFormatRGBA16Float, MTLPixelFormatR32Uint}, .depth_format = static_cast<std::uint32_t>(depth ? MTLPixelFormatDepth32Float : MTLPixelFormatInvalid), .sample_count = 4U
    };
    const auto steps = fitted(std::span{&step, 1UZ}, pass, earlier);
    const auto drawing = data::outcomes::alternative<Drawing>(steps.front());
    REQUIRE(drawing.has_value());
    const auto& state = *drawing->draws.front().pass.kernel.raster;
    CHECK(state.targets.front().format == MTLPixelFormatRGBA16Float);
    CHECK(state.targets.front().blend == scheduling_blend_over);
    CHECK(state.targets.front().written == written);
    CHECK_FALSE(state.targets[1].written);
    CHECK(state.comparison == (depth ? scheduling_comparison_less : scheduling_comparison_always));
    CHECK(state.deepens == depth);
    CHECK(state.earlier.has_value() == earlier);
    CHECK(state.samples == pass.sample_count);
}

TEST_CASE("draw demand rejects color or depth textures reserved for shader access", "[scheduling]") {
    @autoreleasepool {
        const auto [color_usage, depth_usage, admitted] = GENERATE(table<MTLTextureUsage, MTLTextureUsage, bool>(
            {{MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLTextureUsageRenderTarget, false},
                {MTLTextureUsageRenderTarget, MTLTextureUsageShaderRead, false},
                {MTLTextureUsageUnknown, MTLTextureUsageUnknown, true},
                {MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, MTLTextureUsageRenderTarget, true}}));
        CAPTURE(color_usage, depth_usage);
        const id<MTL4CommandQueue> commands = [MTLCreateSystemDefaultDevice() newMTL4CommandQueue];
        REQUIRE(commands != nil);
        const auto queue = Queue::open(commands, {.validation = shader_validation(NSProcessInfo.processInfo)});
        REQUIRE(queue.has_value());
        constexpr test::metal::Extent extent{.width = 8U, .height = 8U};
        const auto color = extent.texture(commands.device, MTLPixelFormatRGBA16Float, MTLStorageModePrivate, false, color_usage);
        const auto depth = extent.texture(commands.device, MTLPixelFormatDepth32Float, MTLStorageModePrivate, false, depth_usage);
        REQUIRE(color != nil);
        REQUIRE(depth != nil);
        const Kernel kernel{.name = "shade", .raster = Raster{.vertex = "position", .targets = {{.format = color.pixelFormat}}}};
        const Step draw = Drawing{.colors = {{.texture = color}}, .depth = Target{.texture = depth}, .draws = {{.pass = {.kernel = kernel, .grid = MTLSizeMake(3U, 1U, 1U)}}}};
        const auto demand = (*queue)->demand(std::span{&draw, 1UZ});
        REQUIRE(demand.has_value() == admitted);
        CHECK((demand ? demand->unmeasured == 1UZ : demand.error().cause == Cause::invalid));
    }
}

TEST_CASE("a queue that never answers is reported within its patience and gets no second command", "[native][scheduling]") {
    @autoreleasepool {
        constexpr scheduling_pace hurried{.command = 0.008F, .share = 0.5F, .timeout = 0.1F};
        TSTSilentQueue* const silent = [TSTSilentQueue new];
        const auto queue = Queue::open(static_cast<id>(silent), {.validation = shader_validation(NSProcessInfo.processInfo)});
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
