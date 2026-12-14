#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace {

using rasm::test::metal::assert_pixels;
using rasm::test::metal::Buffer_binding;
using rasm::test::metal::checked;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::rgba32f_pass;
using rasm::test::metal::upload_buffer;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double float_tolerance = 0.000002;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Spans selects inclusive hue and luminance intervals across wrap seams and direction", "[gpu][analysis]") {
    @autoreleasepool {
        const auto [axis, low, high, descending, expected] = GENERATE(table<packed_float3, float, float, std::uint32_t, std::array<std::array<float, 4>, 5>>({
            {{1, 0, 0}, 0.9F, 0.1F, 0U, {{{1.0F / 24, 1, 1, 0}, {23.0F / 24, 1, 0, 0}, {0.5F, 0, 1, 0}, {1.0F / 6, 0, 1, 0}, {0, 0, 0, 0}}}},
            {{1, 0, 0}, 0.9F, 0.1F, 1U, {{{-1.0F / 24, 1, 0, 0}, {-23.0F / 24, 1, 1, 0}, {-0.5F, 0, 0, 0}, {-1.0F / 6, 0, 0, 0}, {0, 0, 0, 0}}}},
            {{1, 0, 0}, 1.0F / 6, 0.5F, 0U, {{{1.0F / 24, 0, 0, 0}, {23.0F / 24, 0, 0, 0}, {0.5F, 1, 0, 0}, {1.0F / 6, 1, 0, 0}, {0, 0, 0, 0}}}},
            {{0, 0, 1}, 0.3F, 0.5F, 0U, {{{0.4375F, 1, 0, 0}, {0.4375F, 1, 0, 0}, {0.5F, 1, 0, 0}, {0.25F, 0, 0, 0}, {0, 0, 0, 0}}}},
        }));
        CAPTURE(axis.x, axis.z, low, high, descending);
        const std::array<std::array<float, 4>, 5> stored{{{0.5F, 0, 0.375F, 0.5F}, {0.375F, 0, 0.5F, 0.5F}, {0, 1, 0, 1}, {1, 0, 0, 1}, {0.5F, 0, 0.5F, 0}}};
        const std::array parameters{
            Spans_parameters{
                .axis = axis,
                .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
                .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
                .low = low,
                .high = high,
                .descending = descending,
            },
        };
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array bindings{Buffer_binding{.index = 0, .buffer = upload_buffer(harness, parameters)}};
        assert_pixels(rgba32f_pass(harness, "spans", MTLSizeMake(stored.size(), 1, 1), bindings, stored), expected, float_tolerance);
    }
}
