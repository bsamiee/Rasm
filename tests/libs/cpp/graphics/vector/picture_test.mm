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
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/vector/canvas.hxx"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"
#include "metal/drawing.hxx"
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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto on_metal_3(const Canvas& canvas, std::invocable<id<MTLCommandBuffer>> auto encode) -> void {
    const id<MTLCommandQueue> queue = [canvas.device newCommandQueue];
    const id<MTLCommandBuffer> commands = [queue commandBuffer];
    std::invoke(encode, commands);
    [commands commit];
    [commands waitUntilCompleted];
    REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
}

auto on_metal_4(const Canvas& canvas, id<MTLTexture> output, std::invocable<id<MTL4CommandBuffer>> auto encode) -> void {
    test::metal::Submission submission{checked(present(canvas.queue, Compute_failure::queue, "The canvas has no Metal 4 command queue"))};
    submission.keep(output);
    checked(submission.run(
        std::chrono::seconds{5}, [&](id<MTL4CommandBuffer> commands) { return present(std::invoke(encode, commands), Compute_failure::command, "The picture retained no Metal 4 resources"); }));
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

auto check_square(id<MTLTexture> drawn, simd_double2 shift = simd_double2{0, 0}) -> void {
    const auto expected = test::metal::sampled(side, side, [=](std::uint32_t x, std::uint32_t y) {
        const simd_double2 low{static_cast<double>(x), static_cast<double>(y)};
        const simd_double2 shared = simd_max(simd_min(box.zw + shift, low + 1) - simd_max(box.xy + shift, low), simd_double2{0, 0});
        const auto area = static_cast<float>(shared.x * shared.y);
        return std::array{area, 0.0F, 1 - area, 1.0F};
    });
    CHECK_THAT(test::metal::texels(drawn) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 2e-3}));
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto square(simd_double2 shift = simd_double2{0, 0}) -> Drawing {
    Drawing drawing{side, side, simd_float4{0, 0, 1, 1}};
    drawing.draw(Outline::rectangle(box.x, box.y, box.z - box.x, box.w - box.y), drawing.solid({1, 0, 0, 1}));
    drawing.view.transform.c2 = {.x = static_cast<float>(shift.x), .y = static_cast<float>(shift.y), .z = 1};
    return drawing;
}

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

TEST_CASE("A pixel that two edges cross shows all its parts under more shapes than one round composites", "[gpu][vector]") {
    constexpr std::uint32_t tile = 16;
    constexpr double middle = tile / 2.0 + 0.5;
    const auto [name, draw] = GENERATE(table<std::string_view, decltype(&waited)>({{"waited", waited}, {"blended by Metal 4", blended_4}}));
    CAPTURE(name);
    const auto drawn = [draw](int veils) {
        Drawing drawing{tile, tile};
        drawing.view.regions = 3U;
        const auto whole = drawing.path(Outline::rectangle(0, 0, tile, tile));
        drawing.draw(whole, drawing.solid({0, 0, 0, 1}));
        const auto veil = drawing.solid({0, 0, 0, 0.5F});
        std::ranges::for_each(std::views::indices(veils), [&](int) { drawing.draw(whole, veil); });
        drawing.draw(Outline::rectangle(middle, 0, tile - middle, tile), drawing.solid({1, 0, 0, 1}));
        drawing.draw(Outline::rectangle(0, middle, tile, tile - middle), drawing.solid({0, 0, 1, 1}));
        const Canvas canvas{tile, tile};
        const auto target = canvas.target();
        draw(canvas, *canvas.prepared(drawing), target);
        return test::metal::texels(target);
    };
    @autoreleasepool {
        constexpr test::Tolerance exact{.absolute = 1e-5};
        const auto deep = drawn(2'045);
        CHECK_THAT(deep | std::views::join, Catch::Matchers::RangeEquals(drawn(0) | std::views::join, exact));
        CHECK_THAT(deep | std::views::elements<3>, Catch::Matchers::RangeEquals(std::vector(deep.size(), 1.0F), exact));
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

TEST_CASE("A view cut to a change shows the pixels around it, and none where the change holds nothing", "[vector]") {
    const auto [bounds, corner, extent] = GENERATE(table<simd_float4, std::array<std::uint32_t, 2>, std::array<std::uint32_t, 2>>(
        {{simd_float4{39, 39, 39, 39}, {38, 38}, {2, 2}},
            {simd_float4{39, 39, 38, 38}, {0, 0}, {0, 0}},
            {simd_float4{39, 10, 38, 20}, {0, 0}, {0, 0}},
            {simd_float4{10, 39, 20, 38}, {0, 0}, {0, 0}}}));
    const auto cut = vector_view_changed(square().view, {.bounds = bounds});
    CHECK(std::ranges::equal(cut.extent, extent));
    CHECK(std::ranges::equal(cut.origin, corner));
    CHECK(std::ranges::equal(cut.place, corner));
    CHECK(simd_equal(simd_float2(cut.viewport), simd_float2{side, side}));
}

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
        const auto invalid = [](const test::metal::Answer& result) static {
            CHECK(result.status == scheduling_status_invalid);
            CHECK(result.error.localizedDescription.length > 0U);
        };
        auto broken = drawing;
        broken.shapes.front().path = 1U;
        const auto stated = broken.stated();
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> none{};
        const auto refusal = answered(vector_picture_create, canvas.session.get(), &stated, std::out_ptr(none));
        invalid(refusal);
        CHECK([refusal.error.localizedFailureReason isEqualToString:@"shapes.path"]);
        CHECK(none == nullptr);
        const auto picture = canvas.picture(drawing);
        auto empty = drawing.view;
        empty.extent[0] = 0U;
        const vector_preparation blank{.picture = picture.get(), .views = &empty, .view_count = 1U};
        invalid(answered(vector_picture_prepare, &blank, 1UZ));
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        const auto target = canvas.target();
        const vector_results unmade{.color = target, .inks = target};
        invalid(answered(vector_picture_draw, picture.get(), &unmade, nullptr, nullptr));
        Canvas::draw(*picture, {.color = target});
        check_square(target);
    }
}

}
