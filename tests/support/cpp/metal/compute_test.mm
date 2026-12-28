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
#include <string>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "compute_harness.hpp"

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
        const auto harness = checked(Compute_harness::open());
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

TEST_CASE("A texture bound to the wrong direction is refused before encoding", "[gpu]") {
    @autoreleasepool {
        const auto slot = GENERATE(0UZ, 1UZ);
        CAPTURE(slot);
        const auto harness = checked(Compute_harness::open());
        const auto grid = MTLSizeMake(1U, 1U, 1U);
        constexpr std::array usages{MTLTextureUsageShaderWrite, MTLTextureUsageShaderRead};
        Dispatch pass{
            .entry = "texture_probe",
            .grid = grid,
            .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::array{1.0F}))}},
            .textures = {
                {.index = 0U, .texture = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, usages[0]))},
                {.index = 1U, .texture = checked(harness.texture(grid, MTLPixelFormatRGBA32Float, usages[1]))}
            }
        };
        REQUIRE(harness.compile(std::array<Step, 1>{pass}).has_value());
        pass.textures[slot].texture = checked(harness.texture(grid, pass.textures[slot].texture.pixelFormat, usages[usages.size() - 1U - slot]));
        const auto result = harness.compile(std::array<Step, 1>{pass});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

TEST_CASE("A second draw cannot borrow the first draw's fragment color", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto output = checked(harness.texture(MTLSizeMake(1, 1, 1), MTLPixelFormatRGBA8Unorm, MTLTextureUsageRenderTarget));
        const Render_draw unbound{.vertex_entry = "covering_vertex", .fragment_entry = "solid_fragment"};
        auto bound = unbound;
        bound.fragment_buffers = {{.index = 3U, .buffer = checked(harness.upload(std::array{1.0F, 0.0F, 0.0F, 1.0F}))}};
        Render_pass pass{.colors = {{.texture = output}}, .draws = {bound, bound}};
        REQUIRE(harness.compile(std::array<Step, 1>{pass}).has_value());
        pass.draws.back() = unbound;
        const auto result = harness.compile(std::array<Step, 1>{pass});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

// --- [PIPELINES]

TEST_CASE("Function constant order leaves output unchanged while values and presence select output and bindings", "[gpu]") {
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
        const auto progression = [&](std::span<const Function_constant> values, NSUInteger offset, bool binds_shifts) {
            const Buffer_binding destination{.index = 0U, .buffer = output, .offset = offset};
            const auto enabled = std::ranges::contains(values, stride_slot, &Function_constant::index);
            const auto shift_binding = enabled && binds_shifts ? std::optional{Buffer_binding{.index = shifts_slot, .buffer = input}} : std::nullopt;
            return Step{Dispatch{
                .entry = "constant_probe",
                .grid = MTLSizeMake(shifts.size(), 1U, 1U),
                .buffers = std::views::concat(std::views::single(destination), shift_binding) | std::ranges::to<std::vector>(),
                .constants = std::views::concat(values, std::views::single(Function_constant{.index = shifts_enabled_slot, .value = enabled})) | std::ranges::to<std::vector>()
            }};
        };
        const auto steps = std::views::indices(constants.size())
                           | std::views::transform([&](std::size_t at) { return progression(constants[at], at * sizeof(expected.front()), true); })
                           | std::ranges::to<std::vector>();

        const auto actual = checked(harness.run(steps).and_then([&](const Commit_timing&) { return harness.read<std::array<int, shifts.size() + 1U>>(output); }));
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));

        const auto result = harness.compile(std::array{progression(std::array{addend, zero_stride}, 0U, false)});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

TEST_CASE("An unstitched pipeline cannot stand in for an empty stitching graph", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto word = checked(harness.upload(std::array{1}));
        const Dispatch plain{.entry = "compute_probe", .grid = MTLSizeMake(1, 1, 1), .buffers = {{.index = 2, .buffer = word}, {.index = 5, .buffer = word}, {.index = 7, .buffer = word}}};
        auto stitched = plain;
        stitched.stitched.emplace();
        const auto result = harness.compile(std::array<Step, 2>{plain, stitched});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::pipeline);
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

TEST_CASE("Each step sees what the one before it wrote, over more commands than are in flight at once", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto one = checked(harness.upload(std::array{1}));
        const std::array words{checked(harness.upload(std::array{0})), checked(harness.upload(std::array{0}))};
        constexpr auto rounds = 9U;
        const auto steps = std::views::indices(rounds) | std::views::transform([&](unsigned at) {
            return Step{Dispatch{
                .entry = "compute_probe",
                .grid = MTLSizeMake(1U, 1U, 1U),
                .buffers = {{.index = 2U, .buffer = words[at % words.size()]}, {.index = 5U, .buffer = one}, {.index = 7U, .buffer = words[(at + 1U) % words.size()]}}
            }};
        }) | std::ranges::to<std::vector>();
        CHECK_THAT(checked(harness.run(steps).and_then([&](const Commit_timing&) { return harness.read<int>(words[rounds % words.size()]); })), Catch::Matchers::RangeEquals(std::array{int{rounds}}));
    }
}

TEST_CASE("A long batch reports a complete interval inside its commit for every write", "[gpu]") {
    @autoreleasepool {
        const auto mode = GENERATE(Commit_mode::pass_timestamps, Commit_mode::stage_timestamps_precise);
        CAPTURE(mode);
        const auto harness = checked(Compute_harness::open());
        const auto buffer = checked(harness.buffer(4096U));
        const std::vector<Step> commands(257U, Fill{.buffer = buffer});
        const auto timing = checked(harness.run(commands, mode));
        REQUIRE(timing.spans.size() == commands.size());
        const auto durations = timing.spans | std::views::transform(&Pass_timing::ns);
        CHECK(std::ranges::all_of(durations, [](double duration) { return duration >= 0.0; }));
        const double total_ns = std::ranges::fold_left(durations, 0.0, std::plus{});
        CHECK(total_ns > 0.0);
        CHECK(total_ns <= timing.gpu.seconds() * 1.0e9);
    }
}

TEST_CASE("Outstanding commits keep their own outputs and timing labels across later submissions", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        constexpr std::array addends{41, 17, -5, 199, 27, 10, -33, 77};
        constexpr std::array modes{
            Commit_mode::stage_timestamps_precise,
            Commit_mode::pass_timestamps,
            Commit_mode::unmeasured,
            Commit_mode::pass_timestamps,
            Commit_mode::unmeasured,
            Commit_mode::stage_timestamps_precise,
            Commit_mode::unmeasured,
            Commit_mode::stage_timestamps_precise
        };
        constexpr int source_value = -11;
        const auto source = checked(harness.upload(std::array{source_value}));
        const auto biases = checked(harness.upload(addends));
        const auto output = checked(harness.upload(std::vector(addends.size(), std::numeric_limits<int>::min())));
        const auto labels = std::views::indices(addends.size()) | std::views::transform([](std::size_t at) { return std::to_string(at); }) | std::ranges::to<std::vector>();
        const auto frames = std::views::indices(addends.size()) | std::views::transform([&](std::size_t at) {
            return checked(harness.compile(std::array<Step, 1>{Dispatch{
                .entry = "compute_probe",
                .grid = MTLSizeMake(1U, 1U, 1U),
                .buffers = {{.index = 2U, .buffer = source}, {.index = 5U, .buffer = biases, .offset = at * sizeof(int)}, {.index = 7U, .buffer = output, .offset = at * sizeof(int)}},
                .pass_label = labels[at]
            }}));
        }) | std::ranges::to<std::vector>();
        const auto residency = checked(harness.residency_scope(frames));
        const auto submissions =
            std::views::zip_transform([&](const auto& frame, Commit_mode mode) { return checked(harness.commit(frame, residency, mode)); }, frames, modes) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(submissions.size()) | std::views::reverse, [&](std::size_t at) {
            CAPTURE(at, modes[at]);
            const auto timing = checked(submissions[at].wait());
            const auto reported = timing.spans | std::views::transform(&Pass_timing::label);
            CHECK_THAT(reported, Catch::Matchers::RangeEquals(std::span{labels}.subspan(at, modes[at] == Commit_mode::unmeasured ? 0UZ : 1UZ)));
        });
        const auto expected = addends | std::views::transform([](int bias) { return source_value + bias; });
        CHECK_THAT(checked(harness.read<int>(output)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Depth-tested rendering feeds compute and releases temporary resources after completion", "[gpu]") {
    @autoreleasepool {
        const auto clear_depth = GENERATE(0.0, 0.75);
        CAPTURE(clear_depth);
        const auto harness = checked(Compute_harness::open());
        const auto extent = MTLSizeMake(3U, 2U, 1U);
        const auto count = extent.width * extent.height;
        const std::vector untouched(4U * count, std::numeric_limits<float>::quiet_NaN());
        const auto output = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{untouched})));
        __weak id<MTLTexture> observed_target = nil;
        __weak id<MTLBuffer> observed_uniform = nil;
        const auto submission = [&] {
            @autoreleasepool {
                const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
                observed_target = target;
                MTLTextureDescriptor* const depth_descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                                                  width:extent.width
                                                                                                                 height:extent.height
                                                                                                              mipmapped:NO];
                depth_descriptor.storageMode = MTLStorageModePrivate;
                depth_descriptor.usage = MTLTextureUsageRenderTarget;
                const id<MTLTexture> depth = [harness.device() newTextureWithDescriptor:depth_descriptor];
                REQUIRE(depth != nil);
                const auto draw = [&](MTLCompareFunction comparison, BOOL write_depth, std::array<float, 4> color, MTLColorWriteMask mask = MTLColorWriteMaskAll) {
                    MTLDepthStencilDescriptor* const descriptor = [MTLDepthStencilDescriptor new];
                    descriptor.depthCompareFunction = comparison;
                    descriptor.depthWriteEnabled = write_depth;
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
                const auto scale = checked(harness.upload(std::array{-2.0F}));
                observed_uniform = scale;
                const Dispatch sample{
                    .entry = "texture_probe", .grid = extent, .buffers = {{.index = 0U, .buffer = scale}}, .textures = {{.index = 0U, .texture = output}, {.index = 1U, .texture = target}}
                };
                const auto compiled = checked(harness.compile(std::array<Step, 2>{render, sample}));
                return checked(harness.commit(compiled, checked(harness.residency_scope(std::span{&compiled, 1U}))));
            }
        }();
        const auto pixels = checked(submission.wait().and_then([&](const Commit_timing&) { return harness.read_texture<std::array<float, 4>>(output); }));
        const auto expected = clear_depth == 0.0 ? std::array{-0.5F, -0.25F, -1.0F, 0.75F} : std::array{-1.5F, -1.0F, -0.5F, 0.75F};
        CHECK_THAT(pixels, Catch::Matchers::RangeEquals(std::vector(count, expected)));
        const id<MTLTexture> retained_target = observed_target;
        const id<MTLBuffer> retained_uniform = observed_uniform;
        CHECK(retained_target == nil);
        CHECK(retained_uniform == nil);
    }
}

}
