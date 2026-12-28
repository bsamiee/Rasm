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
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/scheduling/commands.h"
#include "graphics/scheduling/status.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using test::Tolerance;
using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 48;
constexpr metal_packed_float3x2 unmoved{.rows = {{1, 0}, {0, 1}, {0, 0}}};
constexpr simd_double4 box{9.25, 7.5, 33.75, 36.125};
constexpr Tolerance exact{.absolute = 2e-3};

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel : std::array<float, 4> {};

struct Sketch {
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<vector_path> paths{};
    std::vector<vector_node> nodes{};
    std::vector<vector_shape> shapes{};
    std::vector<vector_stroke> strokes{};
    std::vector<vector_paint> paints{};
    std::vector<id<MTLTexture>> images{};

    auto contour(std::span<const simd_double2> corners, bool closed) -> std::uint32_t {
        const auto lines = static_cast<std::uint32_t>(corners.size()) - 1U;
        verbs.push_back(vector_verb_move);
        verbs.append_range(std::views::repeat(vector_verb_line, lines));
        verbs.append_range(std::views::repeat(vector_verb_close, closed ? 1 : 0));
        points.append_range(corners | std::views::transform([](simd_double2 at) static { return packed_float2{static_cast<float>(at.x), static_cast<float>(at.y)}; }));
        return lines + 1U + (closed ? 1U : 0U);
    }

    auto draw(std::uint32_t verb_count, simd_float4 color) -> Sketch& {
        const auto row = static_cast<std::uint32_t>(nodes.size());
        paths.push_back({.verb_count = verb_count});
        nodes.push_back({.transform = unmoved, .opacity = 1, .kind = vector_node_kind_shape, .blend_mode = blending_mode_code_normal, .item = row, .count = 0U, .id = row + 7U});
        shapes.push_back({.path = row, .stroke = vector_none, .paint = row, .overprint = 0U, .fill_rule = vector_fill_rule_nonzero, .paint_space = vector_paint_space_path});
        paints.push_back({.frame = unmoved, .tint = {color.x, color.y, color.z, color.w}, .kind = vector_paint_kind_solid});
        return *this;
    }

    auto add(std::span<const simd_double2> corners, simd_float4 color) -> Sketch& { return draw(contour(corners, true), color); }

    auto drawing() const -> vector_drawing {
        return {
            .paths = {.paths = paths.data(), .path_count = paths.size(), .verbs = verbs.data(), .verb_count = verbs.size(), .points = points.data(), .point_count = points.size()},
            .nodes = nodes.data(),
            .node_count = nodes.size(),
            .shapes = shapes.data(),
            .shape_count = shapes.size(),
            .strokes = strokes.data(),
            .stroke_count = strokes.size(),
            .paints = paints.data(),
            .paint_count = paints.size(),
            .images = reinterpret_cast<const __unsafe_unretained id<MTLTexture>*>(images.data()),
            .image_count = images.size()
        };
    }
};

struct Answer {
    scheduling_status status;
    NSError* _Nullable error;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto answered(std::invocable<void**> auto call) -> Answer {
    void* error = nullptr;
    const auto status = std::invoke(call, &error);
    return {.status = status, .error = (__bridge_transfer NSError*)error};
}

auto done(std::invocable<void**> auto call) -> void {
    const auto [status, error] = answered(call);
    INFO((error != nil ? error.description.UTF8String : ""));
    REQUIRE(status == scheduling_status_done);
}

auto view(simd_double2 shift = {0, 0}, float spread = 0) -> vector_view {
    return {
        .transform = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = static_cast<float>(shift.x), .y = static_cast<float>(shift.y), .z = 1}},
        .background = {0, 0, 1, 1},
        .origin = {0U, 0U},
        .extent = {side, side},
        .place = {0U, 0U},
        .regions = 64U,
        .flatness = 0x1p-9F,
        .spread = spread
    };
}

struct Bench {
    Operation_stage stage{side, side};
    id<MTLCommandQueue> before = [stage.device newCommandQueue];

    auto picture(const Sketch& sketch) const -> std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> {
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> held{};
        const auto drawing = sketch.drawing();
        done([&](void** error) { return vector_picture_create(stage.session.get(), &drawing, std::out_ptr(held), error); });
        return held;
    }

    auto target(MTLPixelFormat format = MTLPixelFormatRGBA32Float) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:side height:side mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        return [stage.device newTextureWithDescriptor:descriptor];
    }

    template <typename Item>
    static auto texels(id<MTLTexture> texture) -> std::vector<Item> {
        std::vector<Item> held(std::size_t{side} * side);
        [texture getBytes:held.data() bytesPerRow:side * sizeof(Item) fromRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U];
        return held;
    }

    static auto prepare(vector_picture& picture, const vector_view& seen, std::uint32_t wanted = 0U) -> void {
        const vector_preparation preparation{.picture = &picture, .views = &seen, .view_count = 1U, .scratch = 0U, .wanted = wanted};
        done([&](void** error) { return vector_picture_prepare(&preparation, 1U, error); });
    }

    auto on_metal_3(std::invocable<id<MTLCommandBuffer>> auto encode) const -> void {
        const id<MTLCommandBuffer> commands = [before commandBuffer];
        std::invoke(encode, commands);
        [commands commit];
        [commands waitUntilCompleted];
        REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
    }

    auto on_metal_4(id<MTLTexture> output, std::invocable<id<MTL4CommandBuffer>> auto encode) const -> void {
        const id<MTL4CommandAllocator> allocator = [stage.device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [stage.device newCommandBuffer];
        const id<MTLSharedEvent> ended = [stage.device newSharedEvent];
        const id<MTLResidencySet> resident = [stage.device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        [resident addAllocation:output];
        [resident commit];
        [commands beginCommandBufferWithAllocator:allocator];
        [commands useResidencySet:resident];
        const id retained = std::invoke(encode, commands);
        [commands endCommandBuffer];
        [stage.queue commit:&commands count:1U];
        [stage.queue signalEvent:ended value:1U];
        REQUIRE([ended waitUntilSignaledValue:1U timeoutMS:5000U]);
        CHECK(retained != nil);
    }

    static auto blend(vector_picture& picture, id<NSObject> encoder, NSUInteger samples) -> id {
        const scheduling_attachments attachments{.color_formats = {MTLPixelFormatRGBA32Float}, .sample_count = static_cast<std::uint32_t>(samples)};
        scheduling_commands lent{.current = encoder, .attachments = &attachments};
        void* retained = nullptr;
        done([&](void** error) { return vector_picture_draw(&picture, nullptr, &lent, &retained, error); });
        return (__bridge_transfer id)retained;
    }

    auto blend_3(vector_picture& picture, id<MTLTexture> output, NSUInteger samples) const -> void {
        MTLTextureDescriptor* const samplings = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:output.pixelFormat width:side height:side mipmapped:NO];
        samplings.usage = MTLTextureUsageRenderTarget;
        samplings.textureType = MTLTextureType2DMultisample;
        samplings.sampleCount = samples;
        samplings.storageMode = MTLStorageModePrivate;
        on_metal_3([&](id<MTLCommandBuffer> commands) {
            MTLRenderPassDescriptor* const descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
            descriptor.colorAttachments[0].texture = samples > 1U ? [stage.device newTextureWithDescriptor:samplings] : output;
            descriptor.colorAttachments[0].resolveTexture = samples > 1U ? output : nil;
            descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
            descriptor.colorAttachments[0].storeAction = samples > 1U ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
            const id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:descriptor];
            const id retained = blend(picture, encoder, samples);
            [encoder endEncoding];
            [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
                static_cast<void>(retained);
            }];
        });
    }

    auto blended_4(vector_picture& picture, id<MTLTexture> output) const -> void {
        on_metal_4(output, [&](id<MTL4CommandBuffer> commands) {
            MTL4RenderPassDescriptor* const descriptor = [MTL4RenderPassDescriptor new];
            descriptor.colorAttachments[0].texture = output;
            descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
            descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
            const id<MTL4RenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:descriptor];
            const id retained = blend(picture, encoder, 1U);
            [encoder endEncoding];
            return retained;
        });
    }

    // --- [ROUTES]

    static auto draw(vector_picture& picture, id<MTLTexture> output, scheduling_commands* commands, void** retained) -> void {
        const vector_results results{.color = output};
        done([&](void** error) { return vector_picture_draw(&picture, &results, commands, retained, error); });
    }

    auto waited(vector_picture& picture, id<MTLTexture> output) const -> void { draw(picture, output, nullptr, nullptr); }

    auto recorded_3(vector_picture& picture, id<MTLTexture> output) const -> void {
        on_metal_3([&](id<MTLCommandBuffer> commands) {
            scheduling_commands lent{.current = commands};
            draw(picture, output, &lent, nullptr);
        });
    }

    auto recorded_4(vector_picture& picture, id<MTLTexture> output) const -> void {
        on_metal_4(output, [&](id<MTL4CommandBuffer> commands) {
            scheduling_commands lent{.current = commands};
            void* retained = nullptr;
            draw(picture, output, &lent, &retained);
            return (__bridge_transfer id)retained;
        });
    }

    auto blended_3(vector_picture& picture, id<MTLTexture> output) const -> void { blend_3(picture, output, 1U); }

    auto sampled_3(vector_picture& picture, id<MTLTexture> output) const -> void { blend_3(picture, output, 4U); }

    auto drawn(vector_picture& picture, const vector_view& seen, std::invocable<const Bench&, vector_picture&, id<MTLTexture>> auto route) const -> std::vector<Texel> {
        const auto output = target();
        prepare(picture, seen);
        std::invoke(route, *this, picture, output);
        return texels<Texel>(output);
    }
};

// --- [OUTLINES]

auto square() -> std::array<simd_double2, 4> { return {box.xy, box.zy, box.zw, box.xw}; }

auto covered(std::uint32_t pixel, simd_double2 shift = {0, 0}) -> double {
    const auto low = simd_double(simd_uint2{pixel % side, pixel / side});
    const simd_double2 overlap = simd_max(simd_min(box.zw + shift, low + 1) - simd_max(box.xy + shift, low), simd_double2{0, 0});
    return overlap.x * overlap.y;
}

auto red_over_blue(simd_double2 shift = {0, 0}) -> std::vector<std::array<double, 4>> {
    return std::views::indices(side * side) | std::views::transform([=](std::uint32_t pixel) {
        const auto area = covered(pixel, shift);
        return std::array{area, 0.0, 1 - area, 1.0};
    }) | std::ranges::to<std::vector>();
}

auto close(Tolerance tolerance) {
    return [=](const auto& actual, const auto& expected) {
        return std::ranges::equal(actual, expected, [=](auto one, auto other) { return tolerance(static_cast<double>(one), static_cast<double>(other)); });
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture has the exact area of its outline in every pixel by every route into a target", "[gpu][vector][pictures]") {
    const auto [name, route] = GENERATE(table<std::string, void (Bench::*)(vector_picture&, id<MTLTexture>) const>(
        {{"waited", &Bench::waited},
            {"recorded 3", &Bench::recorded_3},
            {"recorded 4", &Bench::recorded_4},
            {"blended 3", &Bench::blended_3},
            {"sampled 3", &Bench::sampled_3},
            {"blended 4", &Bench::blended_4}}));
    CAPTURE(name);
    @autoreleasepool {
        const Bench bench;
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        std::ranges::for_each(std::array{simd_double2{0, 0}, simd_double2{4.5, -3.25}, simd_double2{-20, 12}, simd_double2{200, 0}}, [&](simd_double2 shift) {
            CAPTURE(shift.x, shift.y);
            CHECK_THAT(bench.drawn(*held, view(shift), route), RangeEquals(red_over_blue(shift), close(exact)));
        });
    }
}

TEST_CASE("One draw fills color, coverage and the names of nodes alike", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench;
        const std::array<simd_double2, 4> half{{{0, 0}, {side, 0}, {side, 24}, {0, 24}}};
        const auto held = bench.picture(Sketch{}.add(half, {0, 1, 0, 0.5F}).add(square(), {1, 0, 0, 0.25F}));
        const auto seen = view();
        const vector_results results{.color = bench.target(), .coverage = bench.target(), .identity = bench.target(MTLPixelFormatR32Uint)};
        Bench::prepare(*held, seen, 1U << vector_picture_role_color | 1U << vector_picture_role_coverage | 1U << vector_picture_role_identity);
        done([&](void** error) { return vector_picture_draw(held.get(), &results, nullptr, nullptr, error); });
        const auto color = Bench::texels<Texel>(results.color);
        const auto coverage = Bench::texels<Texel>(results.coverage);
        const auto names = Bench::texels<std::uint32_t>(results.identity);
        const auto at = [](std::size_t x, std::size_t y) static { return y * side + x; };
        CHECK(names[at(20, 12)] == 8U);
        CHECK(names[at(2, 12)] == 7U);
        CHECK(names[at(2, 40)] == 0U);
        CHECK(exact(static_cast<double>(coverage[at(20, 12)][0]), 1.0));
        CHECK(exact(static_cast<double>(coverage[at(2, 12)][0]), 1.0));
        CHECK(exact(static_cast<double>(coverage[at(2, 40)][0]), 0.0));
        CHECK(exact(static_cast<double>(color[at(20, 12)][0]), 0.25));
        CHECK(exact(static_cast<double>(color[at(20, 12)][1]), 0.375));
        CHECK(exact(static_cast<double>(color[at(2, 12)][1]), 0.5));
    }
}

TEST_CASE("A changed drawing shows after an update, and an equal one keeps its views", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench;
        auto sketch = Sketch{}.add(square(), {0, 1, 0, 1});
        const auto held = bench.picture(sketch);
        REQUIRE_FALSE(std::ranges::equal(bench.drawn(*held, view(), &Bench::waited), red_over_blue(), close(exact)));
        const auto changed = [&] {
            const auto drawing = sketch.drawing();
            packed_float4 bounds{};
            done([&](void** error) { return vector_picture_update(held.get(), &drawing, &bounds, error); });
            return bounds;
        };
        const auto drawable = [&] {
            const vector_results results{.color = bench.target()};
            return answered([&](void** error) { return vector_picture_draw(held.get(), &results, nullptr, nullptr, error); }).status;
        };
        const auto equal = changed();
        CHECK((equal.x == 0 && equal.y == 0 && equal.z == 0 && equal.w == 0));
        CHECK(drawable() == scheduling_status_done);
        sketch.paints.front().tint = {1, 0, 0, 1};
        const auto moved = changed();
        CHECK((moved.x <= box.x && moved.y <= box.y && moved.z >= box.z && moved.w >= box.w));
        CHECK(drawable() == scheduling_status_invalid);
        CHECK_THAT(bench.drawn(*held, view(), &Bench::blended_3), RangeEquals(red_over_blue(), close(exact)));
    }
}

TEST_CASE("An image of a paint can be filled after its picture was prepared", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench;
        const auto image = bench.target();
        auto sketch = Sketch{}.add(square(), {1, 1, 1, 1});
        sketch.images = {image};
        sketch.paints.front().kind = vector_paint_kind_image;
        sketch.paints.front().image = std::bit_cast<metal_table_texture>(image.gpuResourceID);
        const auto held = bench.picture(sketch);
        const auto seen = view();
        Bench::prepare(*held, seen);
        const std::vector red(std::size_t{side} * side, std::array{1.0F, 0.0F, 0.0F, 1.0F});
        [image replaceRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U withBytes:red.data() bytesPerRow:side * sizeof(red.front())];
        CHECK_THAT(bench.drawn(*held, seen, &Bench::recorded_3), RangeEquals(red_over_blue(), close(exact)));
    }
}

TEST_CASE("Pictures prepared in one call draw what each draws alone, in views side by side", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench;
        constexpr std::array shifts{simd_double2{0, 0}, simd_double2{-6.5, 3.75}};
        const std::array held{bench.picture(Sketch{}.add(square(), {1, 0, 0, 1})), bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}))};
        const auto halves = shifts | std::views::transform([](simd_double2 shift) static {
            std::array views{view(shift), view(shift)};
            views[0].extent[0] = views[1].extent[0] = views[1].origin[0] = views[1].place[0] = side / 2U;
            return views;
        }) | std::ranges::to<std::vector>();
        const auto stated =
            std::views::zip_transform(
                [](const auto& picture, const auto& views) static { return vector_preparation{.picture = picture.get(), .views = views.data(), .view_count = views.size()}; }, held, halves)
            | std::ranges::to<std::vector>();
        done([&](void** error) { return vector_picture_prepare(stated.data(), stated.size(), error); });
        std::ranges::for_each(std::views::zip(held, shifts), [&](const auto& pair) {
            const auto& [picture, shift] = pair;
            const vector_results results{.color = bench.target()};
            done([&](void** error) { return vector_picture_draw(picture.get(), &results, nullptr, nullptr, error); });
            CHECK_THAT(Bench::texels<Texel>(results.color), RangeEquals(red_over_blue(shift), close(exact)));
        });
        const std::array twice{stated.front(), stated.front()};
        CHECK(answered([&](void** error) { return vector_picture_prepare(twice.data(), twice.size(), error); }).status == scheduling_status_invalid);
    }
}

TEST_CASE("Distances to a square are those of its nearest edge or corner, in the view or beside it", "[gpu][vector][pictures]") {
    const auto shift = GENERATE(simd_double2{0, 0}, simd_double2{-52.5, 6.25}, simd_double2{0, 50});
    CAPTURE(shift.x, shift.y);
    constexpr float reach = 30;
    @autoreleasepool {
        const Bench bench;
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        const vector_results results{.distance = bench.target()};
        Bench::prepare(*held, view(shift, reach), 1U << vector_picture_role_distance);
        done([&](void** error) { return vector_picture_draw(held.get(), &results, nullptr, nullptr, error); });
        const simd_double4 moved = box + simd_make_double4(shift, shift);
        const auto pixels = Bench::texels<Texel>(results.distance);
        std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t pixel) {
            const auto& texel = pixels[pixel];
            const simd_double2 at{static_cast<double>(pixel % side) + 0.5, static_cast<double>(pixel / side) + 0.5};
            const simd_double2 beyond = simd_max(moved.xy - at, at - moved.zw);
            const double distance = simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0);
            const simd_double2 shares = simd_clamp(simd_min(at + 0.5, moved.zw) - simd_max(at - 0.5, moved.xy), simd_double2{0, 0}, simd_double2{1, 1});
            const simd_double2 place = at - static_cast<double>(texel[0]) * simd_double2{double(texel[1]), double(texel[2])};
            const simd_double2 inset = simd_max(moved.xy - place, place - moved.zw);
            CAPTURE(at.x, at.y);
            CHECK(exact(static_cast<double>(texel[0]), std::clamp(distance, -double(reach), double(reach))));
            CHECK(exact(static_cast<double>(texel[3]), shares.x * shares.y));
            CHECK((distance >= double(reach) || std::abs(simd_reduce_max(inset)) < 5e-3));
        });
    }
}

TEST_CASE("Distances to crossed strokes ignore the edges buried where they overlap", "[gpu][vector][pictures]") {
    constexpr std::array<simd_double2, 4> ends{{{5, 9}, {43, 34}, {8, 40}, {39, 6}}};
    constexpr double half_width = 4;
    const auto from_segment = [&](simd_double2 at, std::size_t line) {
        const simd_double2 along = ends[2U * line + 1U] - ends[2U * line];
        return simd_distance(at, ends[2U * line] + std::clamp(simd_dot(at - ends[2U * line], along) / simd_length_squared(along), 0.0, 1.0) * along);
    };
    const auto depth = [&](simd_double2 at) { return std::min(from_segment(at, 0U), from_segment(at, 1U)) - half_width; };
    const auto rim = std::views::indices(std::size_t{32'000}) | std::views::transform([&](std::size_t entry) {
        const std::size_t line = entry / 16'000U;
        const simd_double2 start = ends[2U * line];
        const simd_double2 end = ends[2U * line + 1U];
        const simd_double2 along = simd_normalize(end - start);
        const simd_double2 across{-along.y, along.x};
        const double length = simd_distance(start, end);
        const double cap = half_width * std::numbers::pi;
        const double at = 2 * (length + cap) * static_cast<double>(entry % 16'000U) / 16'000;
        const double turn = (at < 2 * length + cap ? at - 2 * length : at - 2 * length - cap) / half_width;
        const simd_double2 spoke = half_width * (along * std::sin(turn) + across * std::cos(turn));
        return at < length ? start + along * at + across * half_width : at < 2 * length ? start + along * (at - length) - across * half_width : at < 2 * length + cap ? end + spoke : start - spoke;
    }) | std::views::filter([&](simd_double2 at) {
        return depth(at) > -1e-6;
    }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const Bench bench;
        Sketch sketch{};
        const auto first = sketch.contour(std::span{ends}.first(2U), false);
        sketch.draw(first + sketch.contour(std::span{ends}.last(2U), false), {1, 1, 1, 1});
        sketch.shapes.front().stroke = 0U;
        vector_stroke pen{};
        pen.width = 2 * static_cast<float>(half_width);
        pen.start_cap = pen.end_cap = vector_cap_round;
        sketch.strokes = {pen};
        const auto held = bench.picture(sketch);
        const vector_results results{.distance = bench.target()};
        Bench::prepare(*held, view({0, 0}, side), 1U << vector_picture_role_distance);
        done([&](void** error) { return vector_picture_draw(held.get(), &results, nullptr, nullptr, error); });
        const auto expected = std::views::indices(side * side) | std::views::transform([&](std::uint32_t pixel) {
            const auto row = pixel / side;
            const simd_double2 at{pixel % side + 0.5, row + 0.5};
            return std::copysign(std::ranges::min(rim | std::views::transform([at](simd_double2 edge) { return simd_distance(at, edge); })), depth(at));
        });
        CHECK_THAT(
            Bench::texels<Texel>(results.distance) | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[0]); }), RangeEquals(expected, Tolerance{.absolute = 0.02}));
    }
}

TEST_CASE("A drawing, view or result that cannot be drawn is refused with its reason", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench;
        const auto invalid = [](std::invocable<void**> auto call) {
            const auto [status, error] = answered(call);
            CHECK(status == scheduling_status_invalid);
            CHECK(error.localizedDescription.length > 0U);
            return error;
        };
        const auto refused = [&](std::invocable<Sketch&> auto change) {
            auto sketch = Sketch{}.add(square(), {1, 0, 0, 1});
            std::invoke(change, sketch);
            const auto drawing = sketch.drawing();
            std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> held{};
            NSError* const error = invalid([&](void** into) { return vector_picture_create(bench.stage.session.get(), &drawing, std::out_ptr(held), into); });
            CHECK(error.localizedFailureReason.length > 0U);
            CHECK(held == nullptr);
        };
        refused([](Sketch& sketch) static { sketch.shapes.front().path = 1U; });
        refused([](Sketch& sketch) static { sketch.shapes.front().stroke = 0U; });
        refused([](Sketch& sketch) static { sketch.shapes.front().paint = 1U; });
        refused([](Sketch& sketch) static { sketch.nodes.front().item = 1U; });
        refused([](Sketch& sketch) static { sketch.paths.front().verb_count += 1U; });
        refused([](Sketch& sketch) static { sketch.points.pop_back(); });
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        const auto draw = [&](const vector_results& results) { return [&](void** error) { return vector_picture_draw(held.get(), &results, nullptr, nullptr, error); }; };
        const vector_results colored{.color = bench.target()};
        invalid(draw(colored));
        auto empty = view();
        empty.extent[0] = 0U;
        const vector_preparation preparation{.picture = held.get(), .views = &empty, .view_count = 1U};
        invalid([&](void** error) { return vector_picture_prepare(&preparation, 1U, error); });
        Bench::prepare(*held, view());
        const vector_results nothing{};
        const vector_results unnamed{.identity = bench.target()};
        invalid(draw(nothing));
        invalid(draw(unnamed));
        CHECK(answered(draw(colored)).status == scheduling_status_done);
    }
}

}
