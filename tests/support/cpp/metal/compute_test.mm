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
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "compute_harness.hxx"

namespace test::metal {

// --- [TESTS] ---------------------------------------------------------------------------

// --- [BINDINGS]

TEST_CASE("Offset bindings write the multiplication table across partial groups without touching either guard", "[gpu]") {
    @autoreleasepool {
        const auto [width, group] = GENERATE(table<NSUInteger, std::optional<MTLSize>>({{31U, std::nullopt}, {32U, MTLSizeMake(8U, 2U, 1U)}, {33U, MTLSizeMake(8U, 2U, 1U)}}));
        CAPTURE(width);
        constexpr int bias = -97;
        const auto harness = checked(Compute_harness::open());
        const auto grid = MTLSizeMake(width, 3U, 1U);
        const auto columns = std::views::indices(width) | std::views::transform([](NSUInteger x) { return static_cast<int>(x + 1U) - bias; });
        constexpr int sentinel = std::numeric_limits<int>::min() / 2;
        const auto source = std::views::concat(std::views::single(sentinel), columns) | std::ranges::to<std::vector>();
        const auto count = width * grid.height;
        const auto output = checked(harness.upload(std::vector<int>(count + 2U, sentinel)));
        const std::vector bindings{
            Buffer_binding{.index = 7U, .buffer = output, .offset = sizeof(int)},
            Buffer_binding{.index = 2U, .buffer = checked(harness.upload(source)), .offset = sizeof(int)},
            Buffer_binding{.index = 5U, .buffer = checked(harness.upload(std::array{bias}))}
        };
        checked(harness.run(std::array<Step, 1>{Dispatch{.entry = "compute_probe", .grid = grid, .buffers = bindings, .threadgroup = group}}));
        const auto products = std::views::indices(count) | std::views::transform([width](NSUInteger at) { return static_cast<int>((1U + at / width) * (1U + at % width)); });
        const auto expected = std::views::concat(std::views::single(sentinel), products, std::views::single(sentinel)) | std::ranges::to<std::vector>();
        CHECK_THAT(checked(harness.read<int>(output)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("A kernel that reads a slot nothing fills is refused, and runs once each is filled", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto word = checked(harness.upload(std::array{1}));
        const auto missing = GENERATE(0U, 2U, 5U, 7U);
        CAPTURE(missing);
        const auto bindings = std::array{2U, 5U, 7U} | std::views::filter([&](unsigned slot) { return slot != missing; }) | std::views::transform([&](unsigned slot) {
            return Buffer_binding{.index = slot, .buffer = word};
        }) | std::ranges::to<std::vector>();
        const auto ran = harness.run(std::array<Step, 1>{Dispatch{.entry = "compute_probe", .grid = MTLSizeMake(1U, 1U, 1U), .buffers = bindings}});
        CHECK(ran.has_value() == (missing == 0U));
        CHECK((ran.has_value() || ran.error().kind == Compute_failure::binding));
    }
}

// --- [PIPELINES]

TEST_CASE("Function constant order leaves output unchanged while values and presence select it", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        constexpr NSUInteger addend_slot = 0U;
        constexpr NSUInteger stride_slot = 3U;
        constexpr NSUInteger shifts_enabled_slot = 4U;
        constexpr NSUInteger shifts_slot = 5U;
        constexpr Function_constant addend{.index = addend_slot, .value = -41};
        constexpr Function_constant stride{.index = stride_slot, .value = -5};
        constexpr Function_constant zero_stride{.index = stride_slot, .value = 0};
        const std::array constants{
            std::vector{addend, stride}, std::vector{stride, addend}, std::vector{Function_constant{.index = addend_slot, .value = 23}, stride}, std::vector{addend, zero_stride}, std::vector{addend}
        };
        constexpr int sentinel = std::numeric_limits<int>::min();
        constexpr std::array shifts{2, -3, 4};
        constexpr std::array expected{
            std::array{-39, -49, -47, sentinel}, std::array{-39, -49, -47, sentinel}, std::array{25, 15, 17, sentinel}, std::array{-39, -44, -37, sentinel}, std::array{-41, -40, -39, sentinel}
        };
        const auto output = checked(harness.upload(std::vector(expected.size() * expected.front().size(), sentinel)));
        const auto input = checked(harness.upload(shifts));
        const auto progression = [&](std::span<const Function_constant> values, NSUInteger offset) {
            const Buffer_binding destination{.index = 0U, .buffer = output, .offset = offset};
            const auto enabled = std::ranges::contains(values, stride_slot, &Function_constant::index);
            const auto shift_binding = enabled ? std::optional{Buffer_binding{.index = shifts_slot, .buffer = input}} : std::nullopt;
            return Step{Dispatch{
                .entry = "constant_probe",
                .grid = MTLSizeMake(shifts.size(), 1U, 1U),
                .buffers = std::views::concat(std::views::single(destination), shift_binding) | std::ranges::to<std::vector>(),
                .constants = std::views::concat(values, std::views::single(Function_constant{.index = shifts_enabled_slot, .value = enabled})) | std::ranges::to<std::vector>()
            }};
        };
        const auto steps =
            std::views::indices(constants.size()) | std::views::transform([&](std::size_t at) { return progression(constants[at], at * sizeof(expected.front())); }) | std::ranges::to<std::vector>();

        const auto actual = checked(harness.run(steps).and_then([&] { return harness.read<std::array<int, shifts.size() + 1U>>(output); }));
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
    }
}

// --- [TRANSFERS]

TEST_CASE("Texture passes return every texel in place and name the first one a kernel left unwritten", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto grid = MTLSizeMake(3U, 2U, 1U);
        constexpr std::array source{
            std::array{1.0F, -2.0F, 3.0F, 0.125F},
            std::array{-5.0F, 4.0F, 0.5F, 0.5F},
            std::array{7.0F, 6.0F, -4.0F, 0.625F},
            std::array{0.5F, -4.0F, -2.0F, 0.0F},
            std::array{11.0F, -7.0F, 2.0F, 0.25F},
            std::array{-3.0F, 1.0F, 0.5F, 0.75F}
        };
        constexpr std::array expected{
            std::array{-1.0F, 2.0F, -3.0F, 0.375F},
            std::array{5.0F, -4.0F, -0.5F, 0.75F},
            std::array{-7.0F, -6.0F, 4.0F, 0.875F},
            std::array{-0.5F, 4.0F, 2.0F, 0.25F},
            std::array{-11.0F, 7.0F, -2.0F, 0.5F},
            std::array{3.0F, -1.0F, -0.5F, 1.0F}
        };
        const auto input = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{source})));
        Dispatch probe{.entry = "texture_probe", .grid = grid, .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::array{-1.0F}))}}, .textures = {{.index = 1U, .texture = input}}};
        CHECK_THAT(checked(run_rgba32f(harness, probe)), Catch::Matchers::RangeEquals(expected));

        probe.threadgroup = MTLSizeMake(grid.width, 1U, 1U);
        probe.threadgroups = MTLSizeMake(1U, 1U, 1U);
        const auto unwritten = run_rgba32f(harness, std::move(probe));
        REQUIRE_FALSE(unwritten.has_value());
        CHECK(unwritten.error().kind == Compute_failure::readback);
        CHECK(unwritten.error().detail.contains("(0, 1)"));
    }
}

TEST_CASE("Slices and depth planes keep their own texels, and a read under another element type is refused", "[gpu]") {
    @autoreleasepool {
        const auto volume = GENERATE(false, true);
        CAPTURE(volume);
        const auto harness = checked(Compute_harness::open());
        constexpr NSUInteger planes = 2U;
        const auto texels = std::views::iota(1U, 13U) | std::views::transform([](std::uint32_t at) static { return at * 0x01020304U; }) | std::ranges::to<std::vector>();
        const auto extent = MTLSizeMake(3U, 2U, volume ? planes : 1U);
        const auto bytes = std::as_bytes(std::span{texels});
        const Texture_layout layout{.slices = volume ? std::nullopt : std::optional{planes}, .volume = volume};
        const auto made = checked(harness.texture(extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, bytes, layout));
        std::ranges::for_each(std::views::indices(planes), [&](NSUInteger plane) {
            CAPTURE(plane);
            const auto region = MTLRegionMake3D(0U, 0U, volume ? plane : 0U, extent.width, extent.height, 1U);
            const auto slice = volume ? std::nullopt : std::optional{plane};
            CHECK_THAT(checked(harness.read_texture<std::uint32_t>(made, region, 0U, slice)), Catch::Matchers::RangeEquals(std::span{texels}.subspan(plane * 6U, 6U)));
            CHECK_FALSE(harness.read_texture<float>(made, region, 0U, slice).has_value());
        });
        CHECK_FALSE(harness.texture(extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, bytes.first(bytes.size() - sizeof(std::uint32_t)), layout).has_value());
    }
}

// --- [SUBMISSION]

TEST_CASE("Depth-tested rendering feeds compute", "[gpu]") {
    @autoreleasepool {
        const auto [clear_depth, expected] = GENERATE(table<double, std::array<float, 4>>({{0.0, {-0.5F, -0.25F, -1.0F, 0.75F}}, {0.75, {-1.5F, -1.0F, -0.5F, 0.75F}}}));
        CAPTURE(clear_depth);
        const auto harness = checked(Compute_harness::open());
        const auto extent = MTLSizeMake(3U, 2U, 1U);
        const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
        MTLTextureDescriptor* const buried = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:extent.width height:extent.height mipmapped:NO];
        buried.storageMode = MTLStorageModePrivate;
        buried.usage = MTLTextureUsageRenderTarget;
        const id<MTLTexture> depth = [harness.device() newTextureWithDescriptor:buried];
        REQUIRE(depth != nil);
        const auto draw = [&](MTLCompareFunction comparison, BOOL writes, std::array<float, 4> color, MTLColorWriteMask mask = MTLColorWriteMaskAll) {
            MTLDepthStencilDescriptor* const descriptor = [MTLDepthStencilDescriptor new];
            descriptor.depthCompareFunction = comparison;
            descriptor.depthWriteEnabled = writes;
            const id<MTLDepthStencilState> state = [harness.device() newDepthStencilStateWithDescriptor:descriptor];
            REQUIRE(state != nil);
            return Render_draw{
                .vertex_entry = "covering_vertex",
                .fragment_entry = "solid_fragment",
                .fragment_buffers = {{.index = 3U, .buffer = checked(harness.upload(color))}},
                .targets = {{.write_mask = mask}},
                .depth_stencil_state = state
            };
        };
        const Render_pass render{
            .colors = {{.texture = target, .clear = MTLClearColorMake(0.25, 0.125, 0.5, 0.125)}},
            .draws =
                {draw(MTLCompareFunctionLess, YES, {0.75F, 0.5F, 0.25F, 0.25F}),
                    draw(MTLCompareFunctionLess, NO, {1.0F, 1.0F, 1.0F, 1.0F}),
                    draw(MTLCompareFunctionEqual, NO, {0.0F, 0.0F, 0.0F, 0.5F}, MTLColorWriteMaskAlpha)},
            .depth = Depth_attachment{.texture = depth, .clear = clear_depth, .store = MTLStoreActionDontCare}
        };
        const Dispatch sample{
            .entry = "texture_probe", .grid = extent, .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::array{-2.0F}))}}, .textures = {{.index = 1U, .texture = target}}
        };
        CHECK_THAT(checked(run_rgba32f(harness, sample, {render})), Catch::Matchers::RangeEquals(std::vector(extent.width * extent.height, expected)));
    }
}

}
