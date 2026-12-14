#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <variant>
#include <vector>

#include "metal/compute_harness.hpp"

namespace {

using rasm::test::metal::allocations;
using rasm::test::metal::Buffer_binding;
using rasm::test::metal::checked;
using rasm::test::metal::Commit_timing;
using rasm::test::metal::Compute_failure;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::Copy;
using rasm::test::metal::Dispatch;
using rasm::test::metal::Fill;
using rasm::test::metal::Render_pass;
using rasm::test::metal::Texture_binding;
using rasm::test::metal::upload_buffer;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Compute harness returns every GPU-written element and preserves an extra output canary", "[gpu]") {
    @autoreleasepool {
        const auto partial_simd = std::views::iota(1, 36) | std::ranges::to<std::vector>();
        auto partial_expected = std::views::iota(4, 39) | std::ranges::to<std::vector>();
        partial_expected.push_back(-99);
        auto [grid, group, source, expected] = GENERATE_COPY(table<MTLSize, std::optional<MTLSize>, std::vector<std::int32_t>, std::vector<std::int32_t>>({
            {MTLSizeMake(35, 1, 1), std::nullopt, partial_simd, partial_expected},
            {MTLSizeMake(5, 3, 1), MTLSizeMake(4, 2, 1), {-3, 8, 1, 0, 5}, {0, 11, 4, 3, 8, 0, 22, 8, 6, 16, 0, 33, 12, 9, 24, -99}},
        }));
        CAPTURE(grid.width, grid.height);
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array<std::int32_t, 1> bias{3};
        const std::vector<std::int32_t> initialized(expected.size(), -99);
        const auto input = upload_buffer(harness, source);
        const auto constant = upload_buffer(harness, bias);
        const auto output = upload_buffer(harness, initialized);
        const std::array bindings{
            Buffer_binding{.index = 2, .buffer = input},
            Buffer_binding{.index = 5, .buffer = constant},
            Buffer_binding{.index = 7, .buffer = output},
        };
        checked(harness.dispatch("compute_probe", grid, bindings, group));
        REQUIRE_THAT(checked(harness.read<std::int32_t>(output)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Compute harness creates, binds, and reads back shared 2D textures", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const MTLSize extent = MTLSizeMake(3, 2, 1);
        const std::array<std::array<float, 4>, 6> source{
            {
                {1.0F, 0.5F, 0.25F, 0.0F},
                {0.0F, 2.0F, -1.0F, 0.25F},
                {0.5F, 0.5F, 0.5F, 0.5F},
                {-2.0F, 1.0F, 0.0F, 0.75F},
                {3.0F, -0.5F, 4.0F, 0.125F},
                {0.25F, 0.75F, 1.25F, 0.5F},
            },
        };
        const std::array<float, 1> scale{2.0F};
        const auto output = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        const auto input = checked(harness.texture(extent, output.pixelFormat, MTLTextureUsageShaderRead, std::as_bytes(std::span{source})));
        const auto uniform = upload_buffer(harness, scale);
        const std::array buffers{Buffer_binding{.index = 0, .buffer = uniform}};
        const std::array textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = input}};
        checked(harness.dispatch("texture_probe", extent, buffers, std::nullopt, textures));
        const auto expected = source | std::views::transform([scale](const auto& pixel) {
            const auto [red, green, blue, alpha] = pixel;
            return std::array{red * scale[0], green * scale[0], blue * scale[0], alpha + 0.25F};
        }) | std::ranges::to<std::vector>();
        REQUIRE_THAT(checked(harness.read_texture<std::array<float, 4>>(output)), Catch::Matchers::RangeEquals(expected));
        REQUIRE_FALSE((harness.read_texture<std::array<std::uint32_t, 4>>(output)).has_value());
    }
}

TEST_CASE("Compute harness orders Metal 4 commits in flight and reports each GPU interval from commit feedback", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array<std::int32_t, 4> source{1, 2, 3, 4};
        const std::vector<std::int32_t> initialized(source.size(), 0);
        const auto input = upload_buffer(harness, source);
        const auto output = upload_buffer(harness, initialized);
        const auto frame = [&](std::int32_t bias) {
            const std::array<std::variant<Dispatch, Fill, Copy, Render_pass>, 2> steps{
                Fill{.buffer = output, .value = 0U},
                Dispatch{
                    .entry = "compute_probe",
                    .grid = MTLSizeMake(source.size(), 1, 1),
                    .buffers = {{.index = 2, .buffer = input}, {.index = 5, .buffer = upload_buffer(harness, std::array{bias})}, {.index = 7, .buffer = output}},
                },
            };
            return checked(harness.compile(steps));
        };
        const auto first_frame = frame(5);
        const auto second_frame = frame(11);
        const std::array frames{std::span{first_frame}, std::span{second_frame}};
        const auto used = frames | std::views::transform(allocations) | std::views::join | std::ranges::to<std::vector>();
        const auto residency = checked(harness.residency_scope(used));
        const auto first = checked(harness.commit(first_frame, residency));
        const auto second = checked(harness.commit(second_frame, residency));
        const auto earlier = checked(first.wait()).gpu;
        const auto later = checked(second.wait()).gpu;
        CHECK(later.start >= earlier.end);
        REQUIRE_THAT(checked(harness.read<std::int32_t>(output)), Catch::Matchers::RangeEquals(std::array{12, 13, 14, 15}));
    }
}

TEST_CASE("Compute harness releases the buffers of completed work", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        __weak id<MTLBuffer> observed = nil;
        @autoreleasepool {
            const auto filled = upload_buffer(harness, std::array<std::uint32_t, 4>{1U, 2U, 3U, 4U});
            observed = filled;
            const std::array<std::variant<Dispatch, Fill, Copy, Render_pass>, 1> steps{Fill{.buffer = filled, .value = 0xFFU}};
            const auto words = checked(harness.run(steps).and_then([&](const Commit_timing&) { return harness.read<std::uint32_t>(filled); }));
            REQUIRE_THAT(words, Catch::Matchers::RangeEquals(std::array{~0U, ~0U, ~0U, ~0U}));
        }
        const id<MTLBuffer> retained = observed;
        CHECK(retained == nil);
    }
}

TEST_CASE("Compute harness refuses a dispatch that omits, repeats, or overruns a binding its kernel reads", "[gpu]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto word = upload_buffer(harness, std::array<std::int32_t, 1>{7});
        const auto slot = GENERATE(2U, 5U, 7U);
        CAPTURE(slot);
        const std::array valid{Buffer_binding{.index = 2, .buffer = word}, Buffer_binding{.index = 5, .buffer = word}, Buffer_binding{.index = 7, .buffer = word}};
        const auto bound = valid | std::views::filter([slot](const Buffer_binding& binding) { return binding.index != slot; }) | std::ranges::to<std::vector>();
        const std::array malformed{
            bound,
            std::vector{valid[0], valid[1], valid[2], Buffer_binding{.index = slot, .buffer = word}},
            std::vector{bound[0], bound[1], Buffer_binding{.index = slot, .buffer = word, .offset = sizeof(std::int32_t)}},
        };
        std::ranges::for_each(malformed, [&](const std::vector<Buffer_binding>& bindings) {
            const auto refused = harness.dispatch("compute_probe", MTLSizeMake(1, 1, 1), bindings);
            REQUIRE_FALSE(refused.has_value());
            CHECK(refused.error().kind == Compute_failure::binding);
        });
    }
}

}
