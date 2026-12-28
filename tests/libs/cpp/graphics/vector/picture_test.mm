#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/drawing.hpp"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/picture.h"
#include "testing/tolerance.hpp"

namespace {

using test::vector::answered;
using test::vector::Canvas;
using test::vector::done;
using test::vector::Drawing;
using test::vector::Outline;
using test::vector::unmoved;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 48;
constexpr simd_double4 box{9.25, 7.5, 33.75, 36.125};

// --- [TYPES] ---------------------------------------------------------------------------

struct Route {
    std::string_view name;
    void (*draw)(const Canvas&, vector_picture&, id<MTLTexture>);
};

struct Refused {
    void (*change)(Drawing&);
    std::string_view control;
    std::uint32_t row;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto square(simd_double2 shift = simd_double2{0, 0}) -> Drawing {
    Drawing drawing{side, side, simd_float4{0, 0, 1, 1}};
    drawing.draw(drawing.path(Outline::rectangle(box.x, box.y, box.z - box.x, box.w - box.y)), drawing.solid(1, 0, 0, 1));
    drawing.view.transform.c2 = {.x = static_cast<float>(shift.x), .y = static_cast<float>(shift.y), .z = 1};
    return drawing;
}

auto prepared(const Canvas& canvas, const Drawing& drawing) {
    auto picture = canvas.picture(drawing);
    Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
    return picture;
}

auto check_square(id<MTLTexture> drawn, simd_double2 shift = simd_double2{0, 0}) -> void {
    const auto expected = std::views::indices(side * side) | std::views::transform([=](std::uint32_t pixel) {
        const auto row = pixel / side;
        const simd_double2 low{static_cast<double>(pixel % side), static_cast<double>(row)};
        const simd_double2 shared = simd_max(simd_min(box.zw + shift, low + 1) - simd_max(box.xy + shift, low), simd_double2{0, 0});
        const auto area = static_cast<float>(shared.x * shared.y);
        return std::array{area, 0.0F, 1 - area, 1.0F};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(Canvas::texels(drawn) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 2e-3}));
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
    const id<MTL4CommandAllocator> allocator = [canvas.device newCommandAllocator];
    const id<MTL4CommandBuffer> commands = [canvas.device newCommandBuffer];
    const id<MTLSharedEvent> ended = [canvas.device newSharedEvent];
    const id<MTLResidencySet> resident = [canvas.device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    [resident addAllocation:output];
    [resident commit];
    [commands beginCommandBufferWithAllocator:allocator];
    [commands useResidencySet:resident];
    const id retained = std::invoke(encode, commands);
    [commands endCommandBuffer];
    [canvas.queue commit:&commands count:1U];
    [canvas.queue signalEvent:ended value:1U];
    REQUIRE([ended waitUntilSignaledValue:1U timeoutMS:5000U]);
    CHECK(retained != nil);
}

auto recorded(vector_picture& picture, const vector_results* results, id<NSObject> commands, const scheduling_attachments* attachments = nullptr) -> id {
    scheduling_commands lent{.current = commands, .attachments = attachments};
    void* retained = nullptr;
    done([&](void** error) { return vector_picture_draw(&picture, results, &lent, &retained, error); });
    return (__bridge_transfer id)retained;
}

auto blended(vector_picture& picture, id<NSObject> encoder, std::uint32_t samples) -> id {
    const scheduling_attachments attachments{.color_formats = {MTLPixelFormatRGBA32Float}, .sample_count = samples};
    return recorded(picture, nullptr, encoder, &attachments);
}

template <std::uint32_t Samples>
auto blended_3(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    MTLTextureDescriptor* const samplings = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:output.pixelFormat width:side height:side mipmapped:NO];
    samplings.usage = MTLTextureUsageRenderTarget;
    samplings.textureType = MTLTextureType2DMultisample;
    samplings.sampleCount = Samples;
    samplings.storageMode = MTLStorageModePrivate;
    on_metal_3(canvas, [&](id<MTLCommandBuffer> commands) {
        MTLRenderPassDescriptor* const pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = Samples > 1U ? [canvas.device newTextureWithDescriptor:samplings] : output;
        pass.colorAttachments[0].resolveTexture = Samples > 1U ? output : nil;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = Samples > 1U ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
        const id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        const id retained = blended(picture, encoder, Samples);
        [encoder endEncoding];
        [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
            static_cast<void>(retained);
        }];
    });
}

auto blended_4(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_4(canvas, output, [&](id<MTL4CommandBuffer> commands) {
        MTL4RenderPassDescriptor* const pass = [MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture = output;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
        const id<MTL4RenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        const id retained = blended(picture, encoder, 1U);
        [encoder endEncoding];
        return retained;
    });
}

auto written_3(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_3(canvas, [&](id<MTLCommandBuffer> commands) {
        const vector_results results{.color = output};
        scheduling_commands lent{.current = commands};
        done([&](void** error) { return vector_picture_draw(&picture, &results, &lent, nullptr, error); });
    });
}

auto written_4(const Canvas& canvas, vector_picture& picture, id<MTLTexture> output) -> void {
    on_metal_4(canvas, output, [&](id<MTL4CommandBuffer> commands) {
        const vector_results results{.color = output};
        return recorded(picture, &results, commands);
    });
}

auto waited(const Canvas&, vector_picture& picture, id<MTLTexture> output) -> void { Canvas::draw(picture, {.color = output}); }

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture has the exact area of its outline in every pixel by every route into a target", "[gpu][vector]") {
    const auto [name, draw] = GENERATE(values<Route>(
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
        const auto picture = prepared(canvas, square(shift));
        const auto target = canvas.target();
        draw(canvas, *picture, target);
        check_square(target, shift);
    }
}

TEST_CASE("A changed drawing shows once its picture is prepared again, and an equal one keeps its views", "[gpu][vector]") {
    @autoreleasepool {
        const Canvas canvas{side, side};
        const auto changed = square();
        auto drawing = changed;
        drawing.paints.front().tint = {0, 1, 0, 1};
        const auto picture = prepared(canvas, drawing);
        const auto target = canvas.target();
        const auto bounds_after = [&](const Drawing& next) {
            const auto stated = next.stated();
            packed_float4 bounds{};
            done([&](void** error) { return vector_picture_update(picture.get(), &stated, &bounds, error); });
            return simd_double(simd_float4(bounds));
        };
        const vector_results results{.color = target};
        const auto drawable = [&] { return answered([&](void** error) { return vector_picture_draw(picture.get(), &results, nullptr, nullptr, error); }).status; };
        CHECK(simd_equal(bounds_after(drawing), simd_double4{0, 0, 0, 0}));
        CHECK(drawable() == scheduling_status_done);
        const auto moved = bounds_after(changed);
        CHECK((simd_all(moved.xy <= box.xy) && simd_all(moved.zw >= box.zw)));
        CHECK(drawable() == scheduling_status_invalid);
        Canvas::prepare(*picture, std::span{&changed.view, 1UZ});
        Canvas::draw(*picture, results);
        check_square(target);
    }
}

TEST_CASE("An image of a paint can be filled after its picture was prepared", "[gpu][vector]") {
    @autoreleasepool {
        const Canvas canvas{side, side};
        const auto image = canvas.target();
        auto drawing = square();
        drawing.images = {image};
        drawing.paints = {{.image = std::bit_cast<metal_table_texture>(image.gpuResourceID), .frame = unmoved, .tint = {1, 1, 1, 1}, .kind = vector_paint_kind_image}};
        const auto picture = prepared(canvas, drawing);
        const std::vector red(std::size_t{side} * side, std::array{1.0F, 0.0F, 0.0F, 1.0F});
        [image replaceRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U withBytes:red.data() bytesPerRow:side * sizeof(red.front())];
        const auto target = canvas.target();
        written_3(canvas, *picture, target);
        check_square(target);
    }
}

TEST_CASE("Pictures prepared in one call draw what each draws alone", "[gpu][vector]") {
    @autoreleasepool {
        const Canvas canvas{side, side};
        const std::array shifts{simd_double2{0, 0}, simd_double2{-6.5, 3.75}};
        const std::array drawings{square(shifts[0]), square(shifts[1])};
        const std::array pictures{canvas.picture(drawings[0]), canvas.picture(drawings[1])};
        const std::array preparations{
            vector_preparation{.picture = pictures[0].get(), .views = &drawings[0].view, .view_count = 1U},
            vector_preparation{.picture = pictures[1].get(), .views = &drawings[1].view, .view_count = 1U}
        };
        done([&](void** error) { return vector_picture_prepare(preparations.data(), preparations.size(), error); });
        std::ranges::for_each(std::views::zip(pictures, shifts), [&](const auto& pair) {
            const auto& [picture, shift] = pair;
            const auto target = canvas.target();
            Canvas::draw(*picture, {.color = target});
            check_square(target, shift);
        });
    }
}

// --- [REFUSALS]

TEST_CASE("A drawing is refused by the row that cannot be drawn", "[vector]") {
    const auto [change, control, row] = GENERATE(values<Refused>(
        {{[](Drawing& drawing) static { drawing.shapes.front().path = 1U; }, "shapes.path", 1U},
            {[](Drawing& drawing) static { drawing.shapes.front().stroke = 0U; }, "shapes.stroke", 1U},
            {[](Drawing& drawing) static { drawing.shapes.front().paint = 1U; }, "shapes.paint", 1U},
            {[](Drawing& drawing) static { drawing.nodes.front().item = 1U; }, "nodes.item", 1U},
            {[](Drawing& drawing) static { drawing.paths.front().verb_count += 1U; }, "paths.verbs", 0U},
            {[](Drawing& drawing) static { drawing.points.pop_back(); }, "paths.verbs", 0U},
            {[](Drawing& drawing) static { drawing.points[2] = {std::numeric_limits<float>::quiet_NaN(), 0}; }, "paths.points", 3U},
            {[](Drawing& drawing) static {
                 drawing.nodes.clear();
                 drawing.groups = {{.clip = vector_none}};
                 std::ranges::for_each(std::views::indices(2), [&](int) { drawing.node(vector_node_kind_group, 0U).count = 1U; });
                 drawing.node(vector_node_kind_shape, 0U);
             },
                "nodes.count",
                2U},
            {[](Drawing& drawing) static {
                 drawing.nodes.clear();
                 drawing.groups = {{.clip = vector_none}};
                 std::ranges::for_each(std::views::indices(200U), [&](std::uint32_t level) { drawing.node(vector_node_kind_group, 0U).count = 199U - level; });
             },
                "nodes",
                130U}}));
    CAPTURE(control);
    auto drawing = square();
    change(drawing);
    const auto stated = drawing.stated();
    scheduling_refusal refusal{};
    CHECK(vector_drawing_write(&stated, nullptr, nullptr, nullptr, 0U, &refusal) == 0U);
    REQUIRE(refusal.control != nullptr);
    CHECK(std::string_view{refusal.control} == control);
    CHECK(refusal.row == row);
}

TEST_CASE("A picture refuses a drawing, a view or a result it cannot draw, and draws after it", "[gpu][vector]") {
    @autoreleasepool {
        const Canvas canvas{side, side};
        const auto drawing = square();
        const auto invalid = [](std::invocable<void**> auto call) {
            const auto [status, error] = answered(call);
            CHECK(status == scheduling_status_invalid);
            CHECK(error.localizedDescription.length > 0U);
            return error;
        };
        auto broken = drawing;
        broken.shapes.front().path = 1U;
        const auto stated = broken.stated();
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> none{};
        NSError* const refusal = invalid([&](void** error) { return vector_picture_create(canvas.session.get(), &stated, std::out_ptr(none), error); });
        CHECK([refusal.localizedFailureReason isEqualToString:@"shapes.path"]);
        CHECK(none == nullptr);
        const auto picture = canvas.picture(drawing);
        const auto target = canvas.target();
        const auto refused = [&](const vector_results& results) { invalid([&](void** error) { return vector_picture_draw(picture.get(), &results, nullptr, nullptr, error); }); };
        refused({.color = target});
        auto empty = drawing.view;
        empty.extent[0] = 0U;
        const vector_preparation blank{.picture = picture.get(), .views = &empty, .view_count = 1U};
        const vector_preparation whole{.picture = picture.get(), .views = &drawing.view, .view_count = 1U};
        const std::array twice{whole, whole};
        invalid([&](void** error) { return vector_picture_prepare(&blank, 1U, error); });
        invalid([&](void** error) { return vector_picture_prepare(twice.data(), twice.size(), error); });
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        refused({});
        refused({.identity = target});
        refused({.distance = target});
        refused({.color = target, .inks = target});
        Canvas::draw(*picture, {.color = target});
        check_square(target);
    }
}

}
