#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "metal/compute_harness.hpp"

namespace test::metal {

// --- [TESTS] ---------------------------------------------------------------------------

// --- [BINDINGS]

TEST_CASE("Offset bindings write the multiplication table across partial groups without touching either guard", "[gpu]") {
    @autoreleasepool {
        const auto [width, group] = GENERATE(table<NSUInteger, std::optional<MTLSize>>({{31U, std::nullopt}, {32U, MTLSizeMake(8U, 2U, 1U)}, {33U, MTLSizeMake(8U, 2U, 1U)}}));
        CAPTURE(width);
        constexpr int bias = -97;
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto grid = MTLSizeMake(width, 3U, 1U);
        const auto columns = std::views::indices(width) | std::views::transform([](NSUInteger x) { return static_cast<int>(x + 1U) - bias; });
        constexpr int sentinel = std::numeric_limits<int>::min() / 2;
        const auto source = std::views::concat(std::views::single(sentinel), columns) | std::ranges::to<std::vector>();
        const auto count = width * grid.height;
        const auto output = checked(harness.upload(std::vector<int>(count + 2U, sentinel)));
        const std::array bindings{
            Buffer_binding{.index = 7U, .buffer = output, .offset = sizeof(int)},
            Buffer_binding{.index = 2U, .buffer = checked(harness.upload(source)), .offset = sizeof(int)},
            Buffer_binding{.index = 5U, .buffer = checked(harness.upload(std::array{bias}))}
        };
        checked(harness.dispatch("compute_probe", grid, bindings, group));
        const auto products = std::views::indices(count) | std::views::transform([width](NSUInteger at) { return static_cast<int>((1U + at / width) * (1U + at % width)); });
        const auto expected = std::views::concat(std::views::single(sentinel), products, std::views::single(sentinel)) | std::ranges::to<std::vector>();
        CHECK_THAT(checked(harness.read<int>(output)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Each active slot requires exactly one aligned binding with room for its argument", "[gpu]") {
    @autoreleasepool {
        constexpr std::array<std::int16_t, 3> halves{7, 11, 13};
        const auto slot = GENERATE(2U, 5U, 7U);
        const auto [copies, offset] = GENERATE(table<unsigned, NSUInteger>({{0U, 0U}, {2U, 0U}, {1U, 1U}, {1U, sizeof(int)}, {1U, sizeof(halves)}}));
        CAPTURE(slot, copies, offset);
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto payload = checked(harness.upload(halves));
        const std::array slots{2U, 5U, 7U};
        const auto compile_with = [&](unsigned count, NSUInteger shift) {
            const auto buffers = slots | std::views::transform([&](unsigned index) {
                return std::views::repeat(Buffer_binding{.index = index, .buffer = payload, .offset = index == slot ? shift : 0U}, index == slot ? count : 1U);
            }) | std::views::join | std::ranges::to<std::vector>();
            return harness.compile(std::array<Step, 1>{Dispatch{.entry = "compute_probe", .grid = MTLSizeMake(1, 1, 1), .buffers = buffers}});
        };
        REQUIRE(compile_with(1U, 0U).has_value());
        const auto refused = compile_with(copies, offset);
        REQUIRE_FALSE(refused.has_value());
        CHECK(refused.error().kind == Compute_failure::binding);
    }
}

TEST_CASE("Threadgroup memory reaches its kernel at the stated index and is refused when absent, misplaced or beyond the device", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr NSUInteger lanes = 4U;
        constexpr NSUInteger staged = lanes * sizeof(int);
        const NSUInteger limit = harness.device().maxThreadgroupMemoryLength;
        const auto refused = GENERATE_COPY(values<std::vector<Threadgroup_memory>>({{}, {{.index = 1U, .length = staged}}, {{.index = 0U, .length = limit + staged}}}));
        const auto lengths = refused | std::views::transform(&Threadgroup_memory::length) | std::ranges::to<std::vector>();
        CAPTURE(lengths);
        const auto sequence = checked(harness.upload(std::array{0, 1, 2, 3, 4, 5, 6, 7}));
        const auto reversal = [&](std::vector<Threadgroup_memory> memory) {
            return std::vector<Step>{Dispatch{
                .entry = "group_reversal",
                .grid = MTLSizeMake(2U * lanes, 1, 1),
                .buffers = {{.index = 0U, .buffer = sequence}},
                .threadgroup_memory = std::move(memory),
                .threadgroup = MTLSizeMake(lanes, 1, 1)
            }};
        };
        const auto reversed = checked(harness.run(reversal({{.index = 0U, .length = staged}})).and_then([&](const Commit_timing&) { return harness.read<int>(sequence); }));
        CHECK_THAT(reversed, Catch::Matchers::RangeEquals(std::array{3, 2, 1, 0, 7, 6, 5, 4}));
        const auto result = harness.run(reversal(refused));
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

TEST_CASE("An unstitched pipeline cannot stand in for an empty stitching graph", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto word = checked(harness.upload(std::array{1}));
        const Dispatch plain{.entry = "compute_probe", .grid = MTLSizeMake(1, 1, 1), .buffers = {{.index = 2, .buffer = word}, {.index = 5, .buffer = word}, {.index = 7, .buffer = word}}};
        auto stitched = plain;
        stitched.stitched.emplace();
        const auto result = harness.compile(std::array<Step, 2>{plain, stitched});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::pipeline);
    }
}

TEST_CASE("A texture bound to the wrong direction is refused before encoding", "[gpu]") {
    @autoreleasepool {
        const auto slot = GENERATE(0UZ, 1UZ);
        CAPTURE(slot);
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto grid = MTLSizeMake(1U, 1U, 1U);
        const auto wrong = slot == 0U ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite;
        const Dispatch pass{
            .entry = "texture_probe",
            .grid = grid,
            .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::array{1.0F}))}},
            .textures = {
                {.index = 0U, .texture = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, wrong))}, {.index = 1U, .texture = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, wrong))}
            }
        };
        const auto result = harness.compile(std::array<Step, 1>{pass});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

TEST_CASE("A second draw cannot borrow the first draw's fragment color", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto output = checked(harness.texture(MTLSizeMake(1, 1, 1), MTLPixelFormatRGBA8Unorm, MTLTextureUsageRenderTarget));
        const Render_draw unbound{.vertex_entry = "covering_vertex", .fragment_entry = "solid_fragment"};
        auto bound = unbound;
        bound.fragment_buffers = {{.index = 3U, .buffer = checked(harness.upload(std::array{1.0F, 0.0F, 0.0F, 1.0F}))}};
        const auto result = harness.compile(std::array<Step, 1>{Render_pass{.colors = {{.texture = output}}, .draws = {bound, unbound}}});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

// --- [PIPELINES]

TEST_CASE("A draw blends its color into the cleared target through separate color and alpha equations behind its write mask", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto target = checked(harness.texture(MTLSizeMake(2, 2, 1), MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget));
        const Blending blending{
            .rgb = {.destination = MTLBlendFactorOneMinusSourceAlpha}, .alpha = {.source = MTLBlendFactorSourceAlpha, .destination = MTLBlendFactorOne, .operation = MTLBlendOperationReverseSubtract}
        };
        const Render_draw draw{
            .vertex_entry = "covering_vertex",
            .fragment_entry = "solid_fragment",
            .fragment_buffers = {{.index = 3U, .buffer = checked(harness.upload(std::array{0.5F, 0.125F, 0.0625F, 0.375F}))}},
            .targets = {{.write_mask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskAlpha, .blending = blending}}
        };
        const std::array steps{Step{Render_pass{.colors = {{.texture = target, .clear = MTLClearColorMake(0.25, 0.5, 0.75, 0.75)}}, .draws = {draw}}}};
        const auto texels = checked(harness.run(steps).and_then([&](const Commit_timing&) { return harness.read_texture<std::array<_Float16, 4>>(target); }));
        const auto blended = texels | std::views::transform([](const std::array<_Float16, 4>& texel) static {
            return std::apply([](auto... channel) { return std::array{static_cast<float>(channel)...}; }, texel);
        }) | std::ranges::to<std::vector>();
        CHECK_THAT(blended, Catch::Matchers::RangeEquals(std::vector(4UZ, std::array{0.65625F, 0.4375F, 0.75F, 0.609375F})));
    }
}

TEST_CASE("Specializations of one entry keep their own constants within one batch", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr std::array addends{-41, 23};
        constexpr NSUInteger width = 3U;
        const auto output = checked(harness.buffer(addends.size() * width * sizeof(int)));
        const auto steps = std::views::indices(addends.size()) | std::views::transform([&](std::size_t at) {
            return Step{Dispatch{
                .entry = "constant_probe",
                .grid = MTLSizeMake(width, 1, 1),
                .buffers = {{.index = 0U, .buffer = output, .offset = at * width * sizeof(int)}},
                .constants = {{.index = 0U, .value = addends[at]}}
            }};
        }) | std::ranges::to<std::vector>();
        const auto written = checked(harness.run(steps).and_then([&](const Commit_timing&) { return harness.read<int>(output); }));
        CHECK_THAT(written, Catch::Matchers::RangeEquals(std::array{-41, -40, -39, 23, 24, 25}));
    }
}

// --- [TRANSFERS]

TEST_CASE("The final texture row needs no trailing padding and the shader never sees the gaps", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto padding = GENERATE(1UZ, 5UZ);
        CAPTURE(padding);
        const auto grid = MTLSizeMake(3U, 2U, 1U);
        const auto stride = grid.width + padding;
        const auto source = std::views::indices(stride + grid.width) | std::views::transform([](std::size_t index) {
            const auto sample = static_cast<float>(index + 1U);
            return std::array{sample, -sample, sample * 0.5F, sample * 0.25F};
        }) | std::ranges::to<std::vector>();
        const auto bytes = std::as_bytes(std::span{source});
        const Texture_layout layout{.bytes_per_row = stride * sizeof(source.front())};
        const auto input = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, bytes, layout));
        const auto output = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        const std::array textures{Texture_binding{.index = 0U, .texture = output}, Texture_binding{.index = 1U, .texture = input}};
        const std::array uniforms{Buffer_binding{.index = 0U, .buffer = checked(harness.upload(std::array{-1.0F}))}};
        checked(harness.dispatch("texture_probe", grid, uniforms, std::nullopt, textures));
        const auto pixels = checked(harness.read_texture<std::array<float, 4>>(output));
        REQUIRE(pixels.size() == grid.width * grid.height);
        std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t at) {
            CAPTURE(at);
            const auto& [red, green, blue, alpha] = pixels[at];
            const auto index = at < grid.width ? at : at + padding;
            CHECK(std::array{-red, -green, -blue, alpha - 0.25F} == source[index]);
        });
        const auto partial = harness.texture(grid, input.pixelFormat, input.usage, bytes.first(bytes.size() - 1U), layout);
        REQUIRE_FALSE(partial.has_value());
        CHECK(partial.error().kind == Compute_failure::texture);
    }
}

TEST_CASE("An array upload refuses data holding fewer slices than it requests, however large the request", "[gpu]") {
    @autoreleasepool {
        const auto slices = GENERATE(2UZ, std::numeric_limits<NSUInteger>::max() / sizeof(float) + 1U);
        CAPTURE(slices);
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr std::array texels{1.0F, -2.0F};
        const auto bytes = std::as_bytes(std::span{texels});
        const auto extent = MTLSizeMake(1, 1, 1);
        REQUIRE(harness.texture(extent, MTLPixelFormatR32Float, MTLTextureUsageShaderRead, bytes, {.slices = texels.size()}).has_value());
        const auto refused = harness.texture(extent, MTLPixelFormatR32Float, MTLTextureUsageShaderRead, bytes.first(sizeof(float)), {.slices = slices});
        REQUIRE_FALSE(refused.has_value());
        CHECK(refused.error().kind == Compute_failure::texture);
    }
}

TEST_CASE("Float texels cannot be read as integers or with a different channel count", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto texture = checked(harness.texture(MTLSizeMake(1, 1, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        const auto integers = harness.read_texture<std::array<std::uint32_t, 4>>(texture);
        const auto pair = harness.read_texture<std::array<float, 2>>(texture);
        REQUIRE_FALSE(integers.has_value());
        CHECK(integers.error().kind == Compute_failure::readback);
        REQUIRE_FALSE(pair.has_value());
        CHECK(pair.error().kind == Compute_failure::readback);
    }
}

TEST_CASE("Readback requires shared storage containing a whole number of elements", "[gpu]") {
    @autoreleasepool {
        const auto [storage, size] =
            GENERATE(table<MTLResourceOptions, NSUInteger>({{MTLResourceStorageModePrivate, sizeof(std::uint32_t)}, {MTLResourceStorageModeShared, sizeof(std::uint32_t) + 1U}}));
        CAPTURE(storage, size);
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const id<MTLBuffer> buffer = [harness.device() newBufferWithLength:size options:storage];
        REQUIRE(buffer != nil);
        const auto refused = harness.read<std::uint32_t>(buffer);
        REQUIRE_FALSE(refused.has_value());
        CHECK(refused.error().kind == Compute_failure::readback);
    }
}

// --- [SUBMISSION]

TEST_CASE("A short copy destination refuses the whole batch before a preceding fill can destroy data", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr std::array original{13, 31};
        const auto image = checked(harness.upload(original));
        const auto short_buffer = checked(harness.upload(std::array{47}));
        const std::array<Step, 2> steps{Fill{.buffer = image}, Copy{.source = image, .destination = short_buffer}};
        const auto result = harness.run(steps);
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
        CHECK_THAT(checked(harness.read<int>(image)), Catch::Matchers::RangeEquals(original));
    }
}

TEST_CASE("A copy cannot write through a residency set that only covers the source", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto source = checked(harness.upload(std::array{37U}));
        const auto target = checked(harness.upload(std::array{19U}));
        const auto covered = checked(harness.compile(std::array<Step, 1>{Fill{.buffer = source}}));
        const auto resident = checked(harness.residency_scope(std::span{&covered, 1U}));
        const auto copy = checked(harness.compile(std::array<Step, 1>{Copy{.source = source, .destination = target}}));
        const auto refused = harness.commit(copy, resident);
        REQUIRE_FALSE(refused.has_value());
        CHECK(refused.error().kind == Compute_failure::binding);
        CHECK_THAT(checked(harness.read<unsigned>(target)), Catch::Matchers::RangeEquals(std::array{19U}));
    }
}

TEST_CASE("A dependent copy sees the preceding commit before a later fill reuses its source", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto source = checked(harness.upload(std::array{0U, 0U}));
        const auto target = checked(harness.upload(std::array{1U, 2U, 3U}));
        const auto first = checked(harness.compile(std::array<Step, 1>{Fill{.buffer = source, .value = 0xFFU}}));
        const auto second = checked(harness.compile(std::array<Step, 2>{Copy{.source = source, .destination = target}, Fill{.buffer = source}}));
        const auto resident = checked(harness.residency_scope(std::span{&second, 1U}));
        const auto write = checked(harness.commit(first, resident));
        const auto copy = checked(harness.commit(second, resident));
        const auto finished = checked(copy.wait());
        CHECK(checked(write.wait()).gpu.end <= finished.gpu.start);
        CHECK_THAT(checked(harness.read<unsigned>(target)), Catch::Matchers::RangeEquals(std::array{~0U, ~0U, 3U}));
        CHECK_THAT(checked(harness.read<unsigned>(source)), Catch::Matchers::RangeEquals(std::array<unsigned, 2>{}));
    }
}

TEST_CASE("A long batch reports a complete interval inside its commit for every write", "[gpu]") {
    @autoreleasepool {
        const auto mode = GENERATE(Commit_mode::pass_timestamps, Commit_mode::stage_timestamps_precise);
        CAPTURE(mode);
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const auto buffer = checked(harness.buffer(4096U));
        const std::vector<Step> commands(257U, Fill{.buffer = buffer});
        const auto timing = checked(harness.run(commands, mode));
        REQUIRE(timing.spans.size() == commands.size());
        CHECK(std::ranges::fold_left(timing.spans | std::views::transform(&Pass_timing::ns), 0.0, std::plus{}) <= timing.gpu.seconds() * 1.0e9);
    }
}

TEST_CASE("Completed commands release their allocations while the queue remains open", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        __weak id<MTLBuffer> observed = nil;
        @autoreleasepool {
            const auto buffer = checked(harness.upload(std::array{1U}));
            observed = buffer;
            REQUIRE(harness.run(std::array<Step, 1>{Fill{.buffer = buffer}}).has_value());
        }
        const id<MTLBuffer> retained = observed;
        CHECK(retained == nil);
    }
}

}
