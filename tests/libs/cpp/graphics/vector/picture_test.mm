#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <concepts>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/vector/drawing.hxx"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace {

using test::metal::answered;
using test::metal::checked;
using test::metal::Compute_failure;
using test::metal::done;
using test::metal::present;
using test::vector::Canvas;
using test::vector::Drawing;
using test::vector::Outline;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 48;
constexpr simd_double4 box{9.25, 7.5, 33.75, 36.125};

// --- [FIXTURES] ------------------------------------------------------------------------

auto square(simd_double2 shift = simd_double2{0, 0}) -> Drawing {
    Drawing drawing{side, side, simd_float4{0, 0, 1, 1}};
    drawing.draw(Outline::rectangle(box.x, box.y, box.z - box.x, box.w - box.y), drawing.solid(1, 0, 0, 1));
    drawing.view.transform.c2 = {.x = static_cast<float>(shift.x), .y = static_cast<float>(shift.y), .z = 1};
    return drawing;
}

auto check_square(id<MTLTexture> drawn, simd_double2 shift = simd_double2{0, 0}) -> void {
    const auto expected = test::metal::sampled(side, side, [=](std::uint32_t x, std::uint32_t y) {
        const simd_double2 low{static_cast<double>(x), static_cast<double>(y)};
        const simd_double2 shared = simd_max(simd_min(box.zw + shift, low + 1) - simd_max(box.xy + shift, low), simd_double2{0, 0});
        const auto area = static_cast<float>(shared.x * shared.y);
        return std::array{area, 0.0F, 1 - area, 1.0F};
    });
    CHECK_THAT(test::metal::texels(drawn) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 2e-3}));
}

// --- [ROUTES]

auto on_metal_3(const Canvas& canvas, std::invocable<id<MTLCommandBuffer>> auto encode) -> void {
    const id<MTLCommandQueue> queue = [canvas.device newCommandQueue];
    const id<MTLCommandBuffer> commands = [queue commandBuffer];
    std::invoke(encode, commands);
    [commands commit];
    [commands waitUntilCompleted];
    REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
}

auto on_metal_4(const Canvas& canvas, id<MTLTexture> output, std::invocable<id<MTL4CommandBuffer>> auto encode) -> void {
    const auto queue = checked(present(canvas.queue, Compute_failure::queue, "The canvas has no Metal 4 command queue"));
    const auto device = queue.device;
    const auto allocator = checked(present([device newCommandAllocator], Compute_failure::command, "Cannot create a Metal 4 command allocator"));
    const id<MTL4CommandBuffer> commands = checked(present([device newCommandBuffer], Compute_failure::command, "Cannot create a Metal 4 command buffer"));
    const auto ended = checked(present([device newSharedEvent], Compute_failure::command, "Cannot create a Metal completion event"));
    const auto resident = checked(present([device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil], Compute_failure::command, "Cannot create a Metal residency set"));
    [resident addAllocation:output];
    [resident commit];
    [commands beginCommandBufferWithAllocator:allocator];
    [commands useResidencySet:resident];
    const id retained = std::invoke(encode, commands);
    [commands endCommandBuffer];
    REQUIRE(retained != nil);
    constexpr auto timeout_ms = 5000U;
    checked(test::metal::commit(queue, commands, allocator, @ [resident, output, retained], std::chrono::milliseconds { timeout_ms }));
    [queue signalEvent:ended value:1U];
    REQUIRE([ended waitUntilSignaledValue:1U timeoutMS:timeout_ms]);
}

auto recorded(vector_picture& picture, scheduling_commands lent, std::optional<const vector_results&> results = {}) -> id {
    void* retained = nullptr;
    done(vector_picture_draw, &picture, results ? &*results : nullptr, &lent, &retained);
    return (__bridge_transfer id)retained;
}

auto blended(vector_picture& picture, std::convertible_to<id> auto commands, std::convertible_to<id> auto pass, id<MTLTexture> texture, id<MTLTexture> resolve = nil) -> id {
    MTLRenderPassColorAttachmentDescriptor* const color = pass.colorAttachments[0];
    color.texture = texture;
    color.resolveTexture = resolve;
    color.loadAction = MTLLoadActionClear;
    color.storeAction = resolve == nil ? MTLStoreActionStore : MTLStoreActionMultisampleResolve;
    color.clearColor = MTLClearColorMake(0, 0, 1, 1);
    const auto encoder = checked(present([commands renderCommandEncoderWithDescriptor:pass], Compute_failure::command, "Cannot create a render command encoder"));
    const scheduling_attachments attachments{.color_formats = {static_cast<std::uint32_t>(texture.pixelFormat)}, .sample_count = static_cast<std::uint32_t>(texture.sampleCount)};
    const id retained = recorded(picture, {.current = encoder, .attachments = &attachments});
    [encoder endEncoding];
    return retained;
}

template <std::uint32_t Samples>
auto blended_3(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_3(canvas, [&](id<MTLCommandBuffer> commands) {
        MTLRenderPassDescriptor* const pass = [MTLRenderPassDescriptor renderPassDescriptor];
        const auto multisampled = [&] {
            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:output.pixelFormat width:output.width height:output.height mipmapped:NO];
            descriptor.usage = MTLTextureUsageRenderTarget;
            descriptor.textureType = MTLTextureType2DMultisample;
            descriptor.sampleCount = Samples;
            descriptor.storageMode = MTLStorageModePrivate;
            return blended(picture, commands, pass, [canvas.device newTextureWithDescriptor:descriptor], output);
        };
        const id retained = Samples > 1U ? multisampled() : blended(picture, commands, pass, output);
        [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
            static_cast<void>(retained);
        }];
    });
}

auto blended_4(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_4(canvas, output, [&](id<MTL4CommandBuffer> commands) { return blended(picture, commands, [MTL4RenderPassDescriptor new], output); });
}

auto written_3(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_3(canvas, [&](id<MTLCommandBuffer> commands) {
        const vector_results results{.color = output};
        scheduling_commands lent{.current = commands};
        done(vector_picture_draw, &picture, &results, &lent, nullptr);
    });
}

auto written_4(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_4(canvas, output, [&](id<MTL4CommandBuffer> commands) {
        const vector_results results{.color = output};
        return recorded(picture, {.current = commands}, results);
    });
}

auto waited(const Canvas&, vector_picture& picture, id<MTLTexture> output) -> void { Canvas::draw(picture, {.color = output}); }

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture has the exact area of its outline in every pixel by every route into a target", "[gpu][vector]") {
    const auto [name, draw] = GENERATE(table<std::string_view, decltype(&waited)>(
        {{"waited", waited},
            {"written by Metal 3", written_3},
            {"written by Metal 4", written_4},
            {"blended by Metal 3", blended_3<1U>},
            {"blended into four samples", blended_3<4U>},
            {"blended by Metal 4", blended_4}}));
    const auto shift = GENERATE(simd_double2{0, 0}, simd_double2{-20.5, 12.25}, simd_double2{200, 0});
    CAPTURE(name, shift.x, shift.y);
    @autoreleasepool {
        const Canvas canvas{side, side};
        const auto picture = canvas.prepared(square(shift));
        const auto target = canvas.target();
        draw(canvas, *picture, target);
        check_square(target, shift);
    }
}

TEST_CASE("New paint shows without a new outline", "[native][gpu][vector]") {
    @autoreleasepool {
        const Canvas canvas{side, side};
        const auto red = square();
        auto green = red;
        green.paints.front().tint = {0, 1, 0, 1};
        const auto picture = canvas.prepared(green);
        const auto target = canvas.target();
        Canvas::draw(*picture, {.color = target});
        REQUIRE(test::metal::texels(target)[side * side / 2U + side / 2U][1] > 0.99F);
        const auto stated = red.stated();
        done(vector_picture_update, picture.get(), &stated, nullptr);
        Canvas::prepare(*picture, std::span{&red.view, 1UZ});
        Canvas::draw(*picture, {.color = target});
        check_square(target);
    }
}

// --- [REFUSALS]

TEST_CASE("A drawing is refused by the row that cannot be drawn", "[vector]") {
    const auto [change, control, row] = GENERATE(table<void (*)(Drawing&), std::string_view, std::uint32_t>(
        {{[](Drawing& drawing) static { drawing.shapes.front().path = 1U; }, "shapes.path", 1U},
            {[](Drawing& drawing) static { drawing.shapes.front().stroke = 0U; }, "shapes.stroke", 1U},
            {[](Drawing& drawing) static { drawing.shapes.front().paint = 1U; }, "shapes.paint", 1U},
            {[](Drawing& drawing) static { drawing.paints.front().kind = vector_paint_kind_image; }, "paints.image", 1U},
            {[](Drawing& drawing) static { drawing.nodes.front().item = 1U; }, "nodes.item", 1U},
            {[](Drawing& drawing) static { drawing.paths.front().verb_count += 1U; }, "paths.verbs", 0U},
            {[](Drawing& drawing) static {
                 drawing.nodes.clear();
                 drawing.groups = {{.clip = vector_none}};
                 std::ranges::for_each(std::views::indices(2), [&](int) { drawing.node(vector_node_kind_group, 0U).count = 1U; });
                 drawing.node(vector_node_kind_shape, 0U);
             },
                "nodes.count",
                2U}}));
    CAPTURE(control);
    auto drawing = square();
    change(drawing);
    const auto stated = drawing.stated();
    scheduling_refusal refusal{};
    CHECK(vector_drawing_write(&stated, nullptr, nullptr, nullptr, 0U, &refusal) == 0U);
    REQUIRE(refusal.control != nullptr);
    CHECK(graphics::scheduling::spelled(refusal.control) == control);
    CHECK(refusal.row == row);
}

TEST_CASE("A picture refuses a drawing, a view or a result it cannot draw, and draws after it", "[native][gpu][vector]") {
    @autoreleasepool {
        const Canvas canvas{side, side};
        const auto drawing = square();
        const auto invalid = [](std::invocable<void**> auto call) {
            const auto [status, error] = answered(call);
            CHECK(status == scheduling_status_invalid);
            return error;
        };
        auto broken = drawing;
        broken.shapes.front().path = 1U;
        const auto stated = broken.stated();
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> none{};
        NSError* const refusal = invalid([&](void** error) { return vector_picture_create(canvas.session.get(), &stated, std::out_ptr(none), error); });
        CHECK(refusal.localizedDescription.length > 0U);
        CHECK([refusal.localizedFailureReason isEqualToString:@"shapes.path"]);
        CHECK(none == nullptr);
        const auto picture = canvas.picture(drawing);
        auto empty = drawing.view;
        empty.extent[0] = 0U;
        const vector_preparation blank{.picture = picture.get(), .views = &empty, .view_count = 1U};
        CHECK(invalid([&](void** error) { return vector_picture_prepare(&blank, 1U, error); }).localizedDescription.length > 0U);
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        const auto target = canvas.target();
        const vector_results unmade{.color = target, .inks = target};
        CHECK(invalid([&](void** error) { return vector_picture_draw(picture.get(), &unmade, nullptr, nullptr, error); }).localizedDescription.length > 0U);
        Canvas::draw(*picture, {.color = target});
        check_square(target);
    }
}

}
