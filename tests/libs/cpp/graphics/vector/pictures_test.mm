#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "graphics/shading/blend.h"
#include "graphics/vector/pictures/pictures.h"
#include "metal/compute_harness.hpp"

namespace {

using test::Tolerance;
using test::metal::checked;
using test::metal::Compute_failure;
using test::metal::present;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 48;
constexpr metal_packed_float3x2 unmoved{.rows = {{1, 0}, {0, 1}, {0, 0}}};
constexpr simd_double4 box{9.25, 7.5, 33.75, 36.125};
constexpr Tolerance same{.absolute = 1e-6};
constexpr Tolerance exact{.absolute = 2e-3};

// --- [TYPES] ---------------------------------------------------------------------------

struct Sketch {
    std::vector<vector_curve> curves{};
    std::vector<vector_subpath> subpaths{};
    std::vector<vector_layer> layers{};
    std::vector<vector_ink> inks{};
    std::vector<vector_paint> paints{};

    auto add(std::span<const vector_curve> outline, simd_float4 color) -> Sketch& {
        curves.append_range(outline);
        subpaths.push_back({.curve_count = static_cast<std::uint32_t>(outline.size()), .closed = 1U});
        layers.push_back(
            {.transform = unmoved, .first_subpath = static_cast<std::uint32_t>(subpaths.size() - 1U), .subpath_count = 1U, .stroke = vector_none, .mask = vector_none, .over = vector_none});
        inks.push_back({.paint = static_cast<std::uint32_t>(paints.size()), .fill_rule = vector_fill_rule_non_zero, .blend_mode = blending_mode_code_normal});
        paints.push_back({.frame = unmoved, .tint = color, .kind = vector_paint_kind_solid});
        return *this;
    }

    auto palette() const -> vector_palette {
        vector_palette made{};
        made.inks = inks.data();
        made.ink_count = inks.size();
        made.paints = paints.data();
        made.paint_count = paints.size();
        return made;
    }

    auto drawing() const -> vector_drawing {
        vector_drawing made{};
        made.curves = curves.data();
        made.curve_count = curves.size();
        made.subpaths = subpaths.data();
        made.subpath_count = subpaths.size();
        made.layers = layers.data();
        made.layer_count = layers.size();
        made.palette = palette();
        return made;
    }
};

struct Answer {
    vector_status status;
    std::string message;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto status_of(auto call) -> Answer {
    const vector_error* error = nullptr;
    const auto status = call(&error);
    const std::string message{vector_error_message_read(error)};
    vector_error_destroy(error);
    return {.status = status, .message = message};
}

auto done(auto call) -> void {
    const auto [status, message] = status_of(call);
    INFO(message);
    REQUIRE(status == vector_status_done);
}

template <typename Made, auto Destroy>
auto made(auto create) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* value = nullptr;
    done([&](auto error) { return create(&value, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{value};
}

auto view(simd_float2 shift = {0, 0}) -> vector_viewport {
    return {
        .transform = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = shift.x, .y = shift.y, .z = 1}},
        .background = simd_float4{0, 0, 1, 1},
        .width = side,
        .height = side,
        .tolerance = 0,
        .dither = 0,
        .encoding = metal_display_encoding_linear_srgb
    };
}

struct Bench {
    explicit Bench(id<MTLDevice> owner = MTLCreateSystemDefaultDevice())
        : device{owner}, queue{[owner newCommandQueue]}, library{made<vector_library, vector_library_destroy>([&](auto value, auto error) {
              const vector_shaders shaders{.path = VECTOR_SHADERS, .bytes = nullptr, .size = 0U};
              return vector_library_open(vector_interface_digest(), (__bridge void*)owner, &shaders, nullptr, scheduling_pace_shared, value, error);
          })} {}

    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    std::unique_ptr<vector_library, std::constant_wrapper<vector_library_destroy>> library;

    auto picture(const Sketch& sketch) const -> std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> {
        const auto drawing = sketch.drawing();
        return made<vector_picture, vector_picture_destroy>([&](auto value, auto error) { return vector_picture_create(library.get(), &drawing, value, error); });
    }

    auto target(MTLTextureUsage usage, NSUInteger samples = 1U) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:side height:side mipmapped:NO];
        descriptor.usage = usage;
        descriptor.textureType = samples > 1U ? MTLTextureType2DMultisample : MTLTextureType2D;
        descriptor.sampleCount = samples;
        descriptor.storageMode = samples > 1U ? MTLStorageModePrivate : MTLStorageModeShared;
        return checked(present([device newTextureWithDescriptor:descriptor], Compute_failure::texture, "target"));
    }

    static auto pixels(id<MTLTexture> texture) -> std::vector<std::array<float, 4>> {
        std::vector<std::array<float, 4>> values(texture.width * texture.height);
        [texture getBytes:values.data()
              bytesPerRow:texture.width * sizeof(std::vector<std::array<float, 4>>::value_type)
               fromRegion:MTLRegionMake2D(0, 0, texture.width, texture.height)
              mipmapLevel:0];
        return values;
    }

    auto drawn(vector_picture& picture, const vector_viewport& seen, MTLTextureUsage usage) const -> std::vector<std::array<float, 4>> {
        const auto output = target(usage);
        done([&](auto error) { return vector_picture_draw(&picture, &seen, (__bridge void*)output, error); });
        return pixels(output);
    }

    auto committed(std::invocable<id<MTLCommandBuffer>> auto encode) const -> void {
        const id<MTLCommandBuffer> commands = [queue commandBuffer];
        std::invoke(encode, commands);
        [commands commit];
        [commands waitUntilCompleted];
        REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
    }

    auto framed(vector_picture& picture, const vector_viewport& seen, NSUInteger samples) const -> std::vector<std::array<float, 4>> {
        const auto output = target(MTLTextureUsageRenderTarget);
        const auto sampled = samples > 1U ? target(MTLTextureUsageRenderTarget, samples) : output;
        const vector_attachments attachments{.color_formats = {MTLPixelFormatRGBA32Float}, .depth_format = 0U, .stencil_format = 0U, .sample_count = static_cast<std::uint32_t>(samples)};
        const id<MTLCommandBuffer> before = [queue commandBuffer];
        done([&](auto error) { return vector_picture_prepare(&picture, &seen, (__bridge void*)before, error); });
        [before commit];
        committed([&](id<MTLCommandBuffer> commands) {
            MTLRenderPassDescriptor* const descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
            descriptor.colorAttachments[0].texture = sampled;
            descriptor.colorAttachments[0].resolveTexture = samples > 1U ? output : nil;
            descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
            descriptor.colorAttachments[0].storeAction = samples > 1U ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
            const auto encoder = checked(present([commands renderCommandEncoderWithDescriptor:descriptor], Compute_failure::command, "render pass"));
            done([&](auto error) { return vector_picture_resolve(&picture, &attachments, (__bridge void*)encoder, error); });
            [encoder endEncoding];
        });
        return pixels(output);
    }

    auto written(vector_picture& picture, const vector_viewport& seen) const -> std::vector<std::array<float, 4>> {
        const auto output = target(MTLTextureUsageShaderWrite);
        committed([&](id<MTLCommandBuffer> commands) {
            done([&](auto error) { return vector_picture_prepare(&picture, &seen, (__bridge void*)commands, error); });
            const auto encoder = checked(present([commands computeCommandEncoder], Compute_failure::command, "compute pass"));
            done([&](auto error) { return vector_picture_write(&picture, (__bridge void*)output, (__bridge void*)encoder, error); });
            [encoder endEncoding];
        });
        return pixels(output);
    }

    auto written_fourth(vector_picture& picture, const vector_viewport& seen) const -> std::vector<std::array<float, 4>> {
        const auto output = target(MTLTextureUsageShaderWrite);
        const id<MTL4CommandQueue> fourth = [device newMTL4CommandQueue];
        const auto allocator = checked(present([device newCommandAllocator], Compute_failure::command, "command allocator"));
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const auto event = checked(present([device newSharedEvent], Compute_failure::queue, "shared event"));
        const auto resident = checked(present([device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil], Compute_failure::command, "residency set"));
        [resident addAllocation:output];
        [resident commit];
        done([&](auto error) { return vector_picture_prepare(&picture, &seen, nullptr, error); });
        [commands beginCommandBufferWithAllocator:allocator];
        [commands useResidencySet:resident];
        const auto encoder = checked(present([commands computeCommandEncoder], Compute_failure::command, "compute pass"));
        done([&](auto error) { return vector_picture_write(&picture, (__bridge void*)output, (__bridge void*)encoder, error); });
        [encoder endEncoding];
        [commands endCommandBuffer];
        const std::array sent{commands};
        [fourth commit:sent.data() count:sent.size()];
        [fourth signalEvent:event value:1U];
        REQUIRE([event waitUntilSignaledValue:1U timeoutMS:1000U]);
        return pixels(output);
    }
};

// --- [OUTLINES]

auto polygon(std::span<const simd_float2> corners) -> std::vector<vector_curve> {
    return std::views::indices(corners.size()) | std::views::transform([&](std::size_t at) { return vector_line(corners[at], corners[(at + 1U) % corners.size()]); }) | std::ranges::to<std::vector>();
}

auto square() -> std::vector<vector_curve> {
    const simd_float4 edge = simd_float(box);
    return polygon(std::array{edge.xy, edge.zy, edge.zw, edge.xw});
}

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

// --- [CASES] ---------------------------------------------------------------------------

TEST_CASE("A picture has the exact area of its outline in every pixel by every route into a target", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench{};
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        const auto seen = view();
        const auto stored = bench.drawn(*held, seen, MTLTextureUsageShaderWrite);
        CHECK_THAT(stored, Catch::Matchers::RangeEquals(red_over_blue(), close(exact)));
        CHECK_THAT(bench.drawn(*held, seen, MTLTextureUsageRenderTarget), Catch::Matchers::RangeEquals(stored, close(same)));
        CHECK_THAT(bench.framed(*held, seen, 1U), Catch::Matchers::RangeEquals(stored, close(same)));
        CHECK_THAT(bench.framed(*held, seen, 4U), Catch::Matchers::RangeEquals(stored, close(same)));
        CHECK_THAT(bench.written(*held, seen), Catch::Matchers::RangeEquals(stored, close(same)));
        CHECK_THAT(bench.written_fourth(*held, seen), Catch::Matchers::RangeEquals(stored, close(same)));
    }
}

TEST_CASE("A picture never drawn before follows its view in the frame of a host", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench{};
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        std::ranges::for_each(std::array{simd_double2{0, 0}, simd_double2{4.5, -3.25}, simd_double2{-20, 12}, simd_double2{200, 0}}, [&](simd_double2 shift) {
            CAPTURE(shift.x, shift.y);
            CHECK_THAT(bench.framed(*held, view(simd_float(shift)), 1U), Catch::Matchers::RangeEquals(red_over_blue(shift), close(exact)));
        });
    }
}

TEST_CASE("New paint shows without a new outline", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench{};
        auto sketch = Sketch{}.add(square(), {0, 1, 0, 1});
        const auto held = bench.picture(sketch);
        REQUIRE_FALSE(std::ranges::equal(bench.drawn(*held, view(), MTLTextureUsageShaderWrite), red_over_blue(), close(exact)));
        sketch.paints.front().tint = simd_float4{1, 0, 0, 1};
        const auto palette = sketch.palette();
        done([&](auto error) { return vector_picture_paint(held.get(), &palette, error); });
        CHECK_THAT(bench.framed(*held, view(), 1U), Catch::Matchers::RangeEquals(red_over_blue(), close(exact)));
    }
}

TEST_CASE("Distances to a square are those of its nearest edge or corner", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench{};
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        const auto output = bench.target(MTLTextureUsageShaderWrite);
        const auto seen = view();
        done([&](auto error) { return vector_distance_draw(held.get(), &seen, 0U, side, (__bridge void*)output, error); });
        const auto expected = std::views::indices(side * side) | std::views::transform([](std::uint32_t pixel) {
            const auto row = pixel / side;
            const simd_double2 at{pixel % side + 0.5, row + 0.5};
            const simd_double2 beyond = simd_max(box.xy - at, at - box.zw);
            return simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0);
        });
        CHECK_THAT(Bench::pixels(output) | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[0]); }), Catch::Matchers::RangeEquals(expected, exact));
    }
}

TEST_CASE("Contours of a cone fill the disks of its levels", "[gpu][vector][pictures]") {
    constexpr simd_double2 center{24.2, 23.6};
    constexpr std::array levels{5.0F, 12.25F, 19.0F};
    @autoreleasepool {
        const Bench bench{};
        const auto source = bench.target(MTLTextureUsageShaderRead);
        const auto cone = std::views::indices(side * side) | std::views::transform([](std::uint32_t pixel) {
            const auto row = pixel / side;
            const simd_double2 at{pixel % side + 0.5, row + 0.5};
            return std::array{static_cast<float>(simd_distance(at, center)), 0.0F, 0.0F, 0.0F};
        }) | std::ranges::to<std::vector>();
        [source replaceRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:0 withBytes:cone.data() bytesPerRow:side * sizeof(std::vector<std::array<float, 4>>::value_type)];
        vector_field field{};
        field.texture = (__bridge void*)source;
        field.levels = levels.data();
        field.level_count = levels.size();
        field.frame = unmoved;
        field.channels = simd_float4{1, 0, 0, 0};
        field.smoothness = 1;
        const auto contours = made<vector_contours, vector_contours_destroy>([&](auto value, auto error) { return vector_contours_trace(bench.library.get(), &field, value, error); });
        const auto lines = vector_contours_read(contours.get());
#pragma clang unsafe_buffer_usage begin
        const std::span subpaths{lines.subpaths, lines.subpath_count};
        const std::span numbers{lines.levels, lines.subpath_count};
        const std::span curves{lines.curves, lines.curve_count};
#pragma clang unsafe_buffer_usage end
        REQUIRE(subpaths.size() == levels.size());
        CHECK(std::ranges::all_of(subpaths, [](const vector_subpath& subpath) static { return subpath.closed == 1U; }));
        std::size_t first = 0U;
        std::ranges::for_each(std::views::zip(subpaths, numbers), [&](const auto& pair) {
            const auto& [subpath, level] = pair;
            const auto ring = curves.subspan(std::exchange(first, first + subpath.curve_count), subpath.curve_count);
            const auto held = bench.picture(Sketch{}.add(ring, {1, 0, 0, 1}));
            const auto filled = bench.drawn(*held, view(), MTLTextureUsageShaderWrite);
            const auto area = std::ranges::fold_left(filled, 0.0, [](double sum, const auto& pixel) static { return sum + static_cast<double>(pixel[0]); });
            const auto radius = static_cast<double>(std::span{levels}[level]);
            CAPTURE(level, area);
            CHECK(std::abs(std::sqrt(area / std::numbers::pi) - radius) < 0.05);
        });
        CHECK(first == curves.size());
    }
}

TEST_CASE("A drawing or view that cannot be drawn is refused with its reason", "[gpu][vector][pictures]") {
    @autoreleasepool {
        const Bench bench{};
        const auto refused = [&](std::invocable<Sketch&> auto change) {
            auto sketch = Sketch{}.add(square(), {1, 0, 0, 1});
            change(sketch);
            const auto drawing = sketch.drawing();
            vector_picture* picture = nullptr;
            const auto [status, message] = status_of([&](auto error) { return vector_picture_create(bench.library.get(), &drawing, &picture, error); });
            const std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> held{picture};
            CHECK(status == vector_status_invalid);
            CHECK(!message.empty());
        };
        refused([](Sketch& sketch) static { sketch.layers.front().mask = 0U; });
        refused([](Sketch& sketch) static { sketch.layers.front().stroke = 0U; });
        refused([](Sketch& sketch) static { sketch.subpaths.front().curve_count = 3U; });
        refused([](Sketch& sketch) static { sketch.inks.front().paint = 1U; });
        refused([](Sketch& sketch) static { sketch.inks.clear(); });
        refused([](Sketch& sketch) static { sketch.paints.front().kind = vector_paint_kind_image; });
        const auto held = bench.picture(Sketch{}.add(square(), {1, 0, 0, 1}));
        auto empty = view();
        empty.width = 0U;
        CHECK(status_of([&](auto error) { return vector_picture_prepare(held.get(), &empty, nullptr, error); }).status == vector_status_invalid);
        CHECK(vector_picture_residency_read(held.get()) == nullptr);
    }
}

}
