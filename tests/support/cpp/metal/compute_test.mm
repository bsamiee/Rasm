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

TEST_CASE("Two sparse threadgroup allocations serve full and partial groups within the padded device budget", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr NSUInteger lanes = 5U;
        constexpr std::array source{2, 3, 5, 7, 11, 13, 17, 19, 23, 29};
        constexpr int sentinel = std::numeric_limits<int>::min();
        constexpr std::array untouched{sentinel, sentinel, sentinel, sentinel};
        const std::vector initial(source.size(), untouched);
        const auto input = checked(harness.upload(source));
        const auto exact_output = checked(harness.upload(initial));
        const auto grouped_output = checked(harness.upload(initial));
        constexpr Threadgroup_memory reversed{.index = 0U, .length = lanes * sizeof(int)};
        constexpr Threadgroup_memory rotated{.index = 3U, .length = lanes * sizeof(std::array<int, 2>)};
        constexpr std::array first_group{std::array{11, -3, 1, 2}, std::array{7, -5, 2, 2}, std::array{5, -7, 3, 2}, std::array{3, -11, 4, 2}, std::array{2, -2, 0, 2}};
        constexpr std::array partial_group{std::array{19, -17, 6, 8}, std::array{17, -19, 7, 8}, std::array{13, -13, 5, 8}, untouched, untouched};
        constexpr std::array last_group{std::array{29, -17, 6, 8}, std::array{23, -19, 7, 8}, std::array{19, -23, 8, 8}, std::array{17, -29, 9, 8}, std::array{13, -13, 5, 8}};
        const auto permutation = [&](id<MTLBuffer> _Nonnull output, std::vector<Threadgroup_memory> memory, std::optional<MTLSize> groups = std::nullopt) {
            return Step{Dispatch{
                .entry = "group_permutation",
                .grid = groups ? MTLSize{} : MTLSizeMake(source.size() - 2U, 1U, 1U),
                .buffers = {{.index = 0U, .buffer = input}, {.index = 7U, .buffer = output}},
                .threadgroup_memory = std::move(memory),
                .threadgroup = MTLSizeMake(lanes, 1U, 1U),
                .threadgroups = groups
            }};
        };
        const auto exact = permutation(exact_output, {rotated, reversed});
        const auto compiled = checked(harness.compile(std::array{exact}));
        const NSUInteger static_bytes = std::get<Kernel>(compiled.front()).pipeline.staticThreadgroupMemoryLength;
        const NSUInteger limit = harness.device().maxThreadgroupMemoryLength;
        constexpr NSUInteger allocation_granule = 16U;
        constexpr NSUInteger rotated_allocation = ((rotated.length + allocation_granule - 1U) / allocation_granule) * allocation_granule;
        CAPTURE(limit, static_bytes);
        REQUIRE(static_bytes > 0U);
        const NSUInteger dynamic_limit = limit - static_bytes;
        const NSUInteger aligned_limit = dynamic_limit - dynamic_limit % allocation_granule;
        const NSUInteger remaining = aligned_limit - rotated_allocation;
        const auto grouped = permutation(grouped_output, {{.index = reversed.index, .length = remaining}, rotated}, MTLSizeMake(source.size() / lanes, 1U, 1U));
        checked(harness.run(std::array{exact, grouped}));
        CHECK_THAT(checked(harness.read<std::array<int, 4>>(exact_output)), Catch::Matchers::RangeEquals(std::views::concat(first_group, partial_group)));
        CHECK_THAT(checked(harness.read<std::array<int, 4>>(grouped_output)), Catch::Matchers::RangeEquals(std::views::concat(first_group, last_group)));

        constexpr NSUInteger maximum = std::numeric_limits<NSUInteger>::max();
        constexpr NSUInteger half_range = maximum / 2U + 1U;
        const std::array<std::vector<Threadgroup_memory>, 8> invalid{{
            {reversed},
            {rotated},
            {reversed, {.index = 1U, .length = rotated.length}},
            {reversed, rotated, reversed},
            {{.index = reversed.index, .length = aligned_limit}, rotated},
            {{.index = reversed.index, .length = remaining + 1U}, {.index = rotated.index, .length = rotated_allocation - 1U}},
            {{.index = reversed.index, .length = maximum}, rotated},
            {{.index = reversed.index, .length = half_range}, {.index = rotated.index, .length = half_range + rotated_allocation}}
        }};
        std::ranges::for_each(invalid, [&](const auto& memory) {
            const auto allocations = memory | std::views::transform([](Threadgroup_memory allocation) { return std::pair{allocation.index, allocation.length}; }) | std::ranges::to<std::vector>();
            CAPTURE(allocations);
            const auto result = harness.compile(std::array{permutation(exact_output, memory)});
            REQUIRE_FALSE(result.has_value());
            CHECK(result.error().kind == Compute_failure::binding);
        });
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
        constexpr auto format = MTLPixelFormatRGBA32Float;
        constexpr std::array usages{MTLTextureUsageShaderWrite, MTLTextureUsageShaderRead};
        Dispatch pass{
            .entry = "texture_probe",
            .grid = grid,
            .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::array{1.0F}))}},
            .textures = {{.index = 0U, .texture = checked(harness.texture(grid, format, usages[0]))}, {.index = 1U, .texture = checked(harness.texture(grid, format, usages[1]))}}
        };
        checked(harness.compile(std::array<Step, 1>{pass}));
        pass.textures[slot].texture = checked(harness.texture(grid, format, usages[usages.size() - 1U - slot]));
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
        Render_pass pass{.colors = {{.texture = output}}, .draws = {bound, bound}};
        checked(harness.compile(std::array<Step, 1>{pass}));
        pass.draws.back() = unbound;
        const auto result = harness.compile(std::array<Step, 1>{pass});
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

TEST_CASE("Constant ordering reuses a pipeline while presence and value control output and bindings", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr NSUInteger addend_slot = 0U;
        constexpr NSUInteger stride_slot = 3U;
        constexpr NSUInteger shifts_enabled_slot = 4U;
        constexpr NSUInteger shifts_slot = 5U;
        constexpr Function_constant addend{.index = addend_slot, .value = -41};
        constexpr Function_constant stride{.index = stride_slot, .value = -5};
        constexpr Function_constant zero_stride{.index = stride_slot, .value = 0};
        const std::array constants{
            std::vector{addend, stride},
            std::vector{stride, addend},
            std::vector{Function_constant{.index = addend_slot, .value = 23}, stride},
            std::vector{addend, zero_stride},
            std::vector{addend}
        };
        constexpr int sentinel = std::numeric_limits<int>::min();
        constexpr std::array shifts{2, -3, 4};
        constexpr std::array expected{
            std::array{-39, -49, -47, sentinel},
            std::array{-39, -49, -47, sentinel},
            std::array{25, 15, 17, sentinel},
            std::array{-39, -44, -37, sentinel},
            std::array{-41, -40, -39, sentinel}
        };
        const auto output = checked(harness.upload(std::vector(expected.size() * expected.front().size(), sentinel)));
        const auto input = checked(harness.upload(shifts));
        const auto progression = [&](std::span<const Function_constant> values, NSUInteger offset, std::optional<Buffer_binding> shift_binding) {
            const Buffer_binding destination{.index = 0U, .buffer = output, .offset = offset};
            const auto supplied = std::ranges::contains(values, stride_slot, &Function_constant::index);
            const auto enabled = std::views::single(Function_constant{.index = shifts_enabled_slot, .value = supplied});
            return Step{Dispatch{
                .entry = "constant_probe",
                .grid = MTLSizeMake(shifts.size(), 1U, 1U),
                .buffers = std::views::concat(std::views::single(destination), shift_binding) | std::ranges::to<std::vector>(),
                .constants = std::views::concat(values, enabled) | std::ranges::to<std::vector>()
            }};
        };
        const auto steps = std::views::indices(constants.size()) | std::views::transform([&](std::size_t at) {
            const auto& values = constants[at];
            const auto supplied = std::ranges::contains(values, stride_slot, &Function_constant::index);
            const auto shifts_argument = supplied ? std::optional{Buffer_binding{.index = shifts_slot, .buffer = input}} : std::nullopt;
            return progression(values, at * sizeof(expected.front()), shifts_argument);
        }) | std::ranges::to<std::vector>();

        const auto commands = checked(harness.compile(steps));
        const auto pipeline = [&](std::size_t at) { return std::get<Kernel>(commands.at(at)).pipeline; };
        CHECK(pipeline(0U) == pipeline(1U));
        CHECK(pipeline(0U) != pipeline(2U));
        CHECK(pipeline(0U) != pipeline(3U));
        CHECK(pipeline(3U) != pipeline(4U));

        const auto resident = checked(harness.residency_scope(std::span{&commands, 1U}));
        checked(checked(harness.commit(commands, resident)).wait());
        CHECK_THAT(checked(harness.read<std::array<int, shifts.size() + 1U>>(output)), Catch::Matchers::RangeEquals(expected));

        const auto result = harness.compile(std::array{progression(std::array{addend, zero_stride}, 0U, std::nullopt)});
        REQUIRE_FALSE(result.has_value());
        CHECK(result.error().kind == Compute_failure::binding);
    }
}

// --- [TRANSFERS]

TEST_CASE("Texture passes read rows without padding and report the first unwritten output", "[gpu]") {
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
        Dispatch probe{
            .entry = "texture_probe",
            .grid = grid,
            .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::array{-1.0F}))}},
            .textures = {{.index = 1U, .texture = input}}
        };
        const auto pixels = rgba32f_pass(harness, probe);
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

        probe.threadgroup = MTLSizeMake(grid.width, 1U, 1U);
        probe.threadgroups = MTLSizeMake(1U, 1U, 1U);
        const auto unwritten = run_rgba32f(harness, std::move(probe));
        REQUIRE_FALSE(unwritten.has_value());
        CHECK(unwritten.error().kind == Compute_failure::readback);
        CHECK(unwritten.error().detail == "texture_probe left RGBA32Float output unwritten at (0, 1)");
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

TEST_CASE("Pitched array uploads preserve each slice for typed and byte readback", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr NSUInteger width = 3U;
        constexpr NSUInteger height = 2U;
        constexpr NSUInteger padding = 2U;
        constexpr std::uint32_t guard = 0xA5A5A5A5U;
        constexpr std::array packed_slices{
            std::to_array<std::uint32_t>({0x01020304U, 0x89ABCDEFU, 0x10203040U, 0U, 0x12345678U, 0xFEDCBA98U}),
            std::to_array<std::uint32_t>({0x87654321U, 0x01000000U, 0xDEADBEEFU, 0x1234U, 0x8765U, 0x80000001U})
        };
        const auto pitched = packed_slices | std::views::transform([&](const auto& slice) {
            const std::span texels{slice};
            return std::views::concat(texels.first(width), std::views::repeat(guard, padding), texels.last(width));
        }) | std::views::join | std::ranges::to<std::vector>();
        constexpr Texture_layout layout{.bytes_per_row = (width + padding) * sizeof(guard), .slices = packed_slices.size()};
        const auto extent = MTLSizeMake(width, height, 1U);
        const auto bytes = std::as_bytes(std::span{pitched});
        const auto texture = checked(harness.texture(extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, bytes, layout));

        const auto short_upload = harness.texture(extent, texture.pixelFormat, texture.usage, bytes.first(bytes.size() - 1U), layout);
        REQUIRE_FALSE(short_upload.has_value());
        CHECK(short_upload.error().kind == Compute_failure::texture);

        std::ranges::for_each(std::views::indices(packed_slices.size()), [&](NSUInteger slice) {
            CAPTURE(slice);
            const auto& expected = packed_slices[slice];
            std::array<std::uint32_t, width * height> native{};
            [texture getBytes:native.data() bytesPerRow:width * sizeof(guard) bytesPerImage:sizeof(native) fromRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U slice:slice];
            REQUIRE_THAT(native, Catch::Matchers::RangeEquals(expected));
            CHECK_THAT(checked(harness.read_texture<std::uint32_t>(texture, slice)), Catch::Matchers::RangeEquals(expected));
            CHECK_THAT(checked(harness.read_texture<std::byte>(texture, slice)), Catch::Matchers::RangeEquals(std::as_bytes(std::span{expected})));
        });

        const auto missing = harness.read_texture<std::uint32_t>(texture);
        REQUIRE_FALSE(missing.has_value());
        CHECK(missing.error().kind == Compute_failure::readback);
        const auto past_end = harness.read_texture<std::byte>(texture, packed_slices.size());
        REQUIRE_FALSE(past_end.has_value());
        CHECK(past_end.error().kind == Compute_failure::readback);
    }
}

TEST_CASE("Native 2D texture readback preserves its texel layout and refuses a slice", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr std::array texels{std::array{1.0F, -2.0F, 3.0F, 0.25F}, std::array{-4.0F, 0.0F, 0.5F, 0.75F}};
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:texels.size() height:1U mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> texture = [harness.device() newTextureWithDescriptor:descriptor];
        REQUIRE(texture != nil);
        [texture replaceRegion:MTLRegionMake2D(0U, 0U, texels.size(), 1U) mipmapLevel:0U withBytes:texels.data() bytesPerRow:sizeof(texels)];
        CHECK_THAT(checked(harness.read_texture<std::array<float, 4>>(texture)), Catch::Matchers::RangeEquals(texels));
        CHECK_THAT(checked(harness.read_texture<std::byte>(texture)), Catch::Matchers::RangeEquals(std::as_bytes(std::span{texels})));
        const auto integers = harness.read_texture<std::array<std::uint32_t, 4>>(texture);
        REQUIRE_FALSE(integers.has_value());
        CHECK(integers.error().kind == Compute_failure::readback);
        const auto pair = harness.read_texture<std::array<float, 2>>(texture);
        REQUIRE_FALSE(pair.has_value());
        CHECK(pair.error().kind == Compute_failure::readback);
        const auto sliced = harness.read_texture<std::byte>(texture, 0U);
        REQUIRE_FALSE(sliced.has_value());
        CHECK(sliced.error().kind == Compute_failure::readback);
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
        const auto durations = timing.spans | std::views::transform(&Pass_timing::ns);
        CHECK(std::ranges::all_of(durations, [](double duration) { return duration >= 0.0; }));
        const double total_ns = std::ranges::fold_left(durations, 0.0, std::plus{});
        CHECK(total_ns > 0.0);
        CHECK(total_ns <= timing.gpu.seconds() * 1.0e9);
    }
}

TEST_CASE("Outstanding commits keep their own outputs and timing labels across later submissions", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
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
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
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
        checked(submission.wait());
        const auto expected = clear_depth == 0.0 ? std::array{-0.5F, -0.25F, -1.0F, 0.75F} : std::array{-1.5F, -1.0F, -0.5F, 0.75F};
        CHECK_THAT(checked(harness.read_texture<std::array<float, 4>>(output)), Catch::Matchers::RangeEquals(std::vector(count, expected)));
        const id<MTLTexture> retained_target = observed_target;
        const id<MTLBuffer> retained_uniform = observed_uniform;
        CHECK(retained_target == nil);
        CHECK(retained_uniform == nil);
    }
}

}
