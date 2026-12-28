#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <random>
#include <ranges>
#include <vector>

#include "columns.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/charts/frame.h"
#include "graphics/charts/series.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr float missing = std::numeric_limits<float>::quiet_NaN();

struct Lines {
    chart_buckets plan;
    std::vector<chart_bucket> buckets;
    std::vector<vector_joint> joints;
    std::vector<float> distances;
    std::vector<vector_ribbon> runs;
    std::vector<chart_anchor> anchors;
};

auto over(float lowest, float highest) -> chart_frame {
    return {.across = value_scale_between(lowest, highest), .up = value_scale_between(-1, 1), .origin = {0, 64}, .extent = {128, -64}, .sweep = 1};
}

auto reduced(const Image& image, const chart_frame& frame, const std::vector<float>& samples, const std::vector<chart_anchor>& earlier = std::vector<chart_anchor>(chart_anchors_per_line)) -> Lines {
    const id<MTLBuffer> numbers = checked(image.gpu.upload(samples));
    const chart_buckets plan = chart_buckets_over(frame, 1, chart_most_buckets, 0);
    const chart_series series{.across = {.scalar = chart_scalar_row}, .up = column(numbers, 0, 1), .rows = static_cast<std::uint32_t>(samples.size()), .anchored = 1};
    const auto room = [&](std::size_t bytes) { return checked(image.gpu.buffer(bytes)); };
    const auto count = std::size_t{plan.count} * chart_joints_per_bucket;
    const id<MTLBuffer> buckets = room(plan.count * sizeof(chart_bucket));
    const id<MTLBuffer> joints = room(count * sizeof(vector_joint));
    const id<MTLBuffer> distances = room(count * sizeof(float));
    const id<MTLBuffer> counts = room(3 * sizeof(std::uint32_t));
    const id<MTLBuffer> runs = room(chart_series_runs(plan) * sizeof(vector_ribbon));
    const id<MTLBuffer> anchors = room(chart_anchors_per_line * sizeof(chart_anchor));
    const std::array<Step, 2> steps{
        test::metal::Dispatch{
            .entry = "chart_series_buckets",
            .buffers = {{.index = 0, .buffer = buckets}, {.index = 1, .buffer = image.uniform(series)}, {.index = 2, .buffer = image.uniform(plan)}, {.index = 3, .buffer = image.uniform(frame)}},
            .indirect_resources = {numbers},
            .threadgroups = MTLSizeMake(plan.count, 1, 1)
        },
        test::metal::Dispatch{
            .entry = "chart_series_lines",
            .buffers =
                {{.index = 0, .buffer = joints},
                    {.index = 1, .buffer = distances},
                    {.index = 2, .buffer = counts},
                    {.index = 3, .buffer = runs},
                    {.index = 4, .buffer = anchors},
                    {.index = 5, .buffer = buckets},
                    {.index = 6, .buffer = checked(image.gpu.upload(earlier))},
                    {.index = 7, .buffer = image.uniform(frame)},
                    {.index = 8, .buffer = image.uniform(plan)},
                    {.index = 9, .buffer = image.uniform(vector_ribbon{.stroke = 5, .beneath = 6, .paint = 7, .beneath_paint = 8, .identity = 9})},
                    {.index = 10, .buffer = image.uniform(series)}},
            .threadgroups = MTLSizeMake(1, 1, 1)
        }
    };
    checked(image.gpu.run(steps));
    auto parts = checked(image.gpu.read<vector_ribbon>(runs));
    parts.resize(checked(image.gpu.read<std::uint32_t>(counts)).front());
    return {
        .plan = plan,
        .buckets = checked(image.gpu.read<chart_bucket>(buckets)),
        .joints = checked(image.gpu.read<vector_joint>(joints)),
        .distances = checked(image.gpu.read<float>(distances)),
        .runs = std::move(parts),
        .anchors = checked(image.gpu.read<chart_anchor>(anchors))
    };
}

auto noise(std::size_t count) -> std::vector<float> {
    std::minstd_rand random{11};
    std::uniform_real_distribution<float> level{-1, 1};
    return std::views::indices(count) | std::views::transform([&](std::size_t) { return level(random); }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each bucket holds the ends and extremes of its own samples", "[gpu]") {
    with_image(1, 1, [](const Image& image) static {
        const auto samples = noise(5000);
        const auto lines = reduced(image, over(700, 3300), samples);
        std::ranges::for_each(std::views::indices(lines.plan.count - 2U), [&](std::uint32_t inner) {
            const auto at = inner + 1U;
            const auto& bucket = lines.buckets[at];
            const float start = (lines.plan.first + static_cast<float>(at)) * lines.plan.size;
            const auto own = samples | std::views::drop(static_cast<std::ptrdiff_t>(std::ceil(start))) | std::views::take(static_cast<std::ptrdiff_t>(lines.plan.size));
            CAPTURE(at, start, lines.plan.size);
            REQUIRE(bucket.rows == static_cast<std::uint32_t>(lines.plan.size));
            CHECK(bucket.least.up == std::ranges::min(own));
            CHECK(bucket.most.up == std::ranges::max(own));
            CHECK(samples[bucket.least.row] == bucket.least.up);
            CHECK(bucket.first.across == start);
            CHECK(bucket.last.across == start + lines.plan.size - 1);
        });
    });
}

TEST_CASE("A missing sample parts a line, and a sample alone keeps a part of its own", "[gpu]") {
    with_image(1, 1, [](const Image& image) static {
        const auto lines = reduced(image, over(0, 6), {0, 0.5F, missing, -0.5F, missing, 0.25F, 0.75F});
        const auto up = [&](std::uint32_t joint) { return lines.joints[joint].values.y; };
        const auto last = [](const vector_ribbon_end& end) static { return end.share > 0 ? end.piece + 1U : end.piece; };
        REQUIRE(lines.runs.size() == 3);
        CHECK(up(lines.runs[0].start.piece) == 0.0F);
        CHECK(up(last(lines.runs[0].end)) == 0.5F);
        CHECK(up(lines.runs[1].start.piece) == -0.5F);
        CHECK(up(last(lines.runs[1].end)) == -0.5F);
        CHECK(up(lines.runs[2].start.piece) == 0.25F);
        CHECK(up(last(lines.runs[2].end)) == 0.75F);
        CHECK(std::ranges::all_of(lines.runs, [](const vector_ribbon& run) static { return run.stroke == 5U && run.paint == 7U && run.identity == 9U; }));
        const float slant = std::hypot(128.0F / 6, 16.0F);
        CHECK_THAT(lines.distances[last(lines.runs[2].end)], Catch::Matchers::WithinRel(2 * slant, 1e-3F));
    });
}

TEST_CASE("Buckets stay at the same values while a chart pans, so a line never shimmers") {
    const auto shift = GENERATE(0.0F, 3.7F, 1001.3F, -512.9F);
    CAPTURE(shift);
    const auto resting = chart_buckets_over(over(0, 1000), 1, chart_most_buckets, 0);
    const auto panned = chart_buckets_over(over(shift, 1000 + shift), 1, chart_most_buckets, 0);
    CHECK(panned.size == resting.size);
    CHECK(panned.first == std::floor(panned.first));
}

TEST_CASE("A page wider than the most buckets takes coarser ones") {
    const chart_frame wide{.across = value_scale_between(0, 1e6F), .up = value_scale_between(-1, 1), .extent = {20000, -64}, .sweep = 1};
    CHECK(chart_buckets_over(wide, 1, 4096, 0).count <= 4096U);
}

TEST_CASE("A sample keeps its place in the dashes and grain of its line while the chart pans", "[gpu]") {
    with_image(1, 1, [](const Image& image) static {
        const auto samples = noise(5000);
        const auto resting = reduced(image, over(700, 1980), samples);
        const auto panned = reduced(image, over(733, 2013), samples, resting.anchors);
        const auto distance = [](const Lines& lines, float row) static {
            const auto found = std::ranges::find(lines.joints, row, [](const vector_joint& joint) static { return joint.values.z; });
            REQUIRE(found != lines.joints.end());
            return lines.distances[static_cast<std::size_t>(std::ranges::distance(lines.joints.begin(), found))];
        };
        const auto row = resting.joints[resting.joints.size() / 4].values.z;
        CHECK_THAT(distance(panned, row), Catch::Matchers::WithinRel(distance(resting, row), 1e-4F));
    });
}

TEST_CASE("The band between a series and a level covers the area between them", "[gpu]") {
    with_image(128, 64, [](const Image& image) static {
        const std::vector<float> samples{0.5F, 0.5F, -0.5F, -0.5F, 1.0F};
        const auto lines = reduced(image, over(0, 4), samples);
        constexpr std::array white{field_knot{.at = 0, .value = {1, 1, 1, 1}}};
        const chart_band band{
            .frame = over(0, 4),
            .page = chart_page_flat(128, 64, shading_color_encoding{}),
            .buckets = lines.plan,
            .colors = {.knots = {.count = 1}, .blend = field_blend_linear},
            .scale = value_scale_between(-1, 1),
            .upper = 0,
            .lower = chart_series_none,
            .level = 0,
            .opacity = 1
        };
        const id<MTLTexture> colors = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
        const id<MTLBuffer> settings = image.uniform(band);
        const std::array<Step, 1> steps{test::metal::Render_pass{
            .colors = {{.texture = colors}},
            .draws = {
                {.vertex_entry = "chart_band_vertex",
                    .fragment_entry = "chart_band_fragment",
                    .vertex_buffers = {{.index = 0, .buffer = settings}},
                    .fragment_buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = checked(image.gpu.upload(lines.buckets))}, {.index = 2, .buffer = image.uniform(white)}},
                    .targets = {{}},
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4}
            }
        }};
        const auto pixels = image.read(colors, steps);
        const float covered = std::ranges::fold_left(pixels | std::views::transform([](const std::array<float, 4>& pixel) static { return pixel[3]; }), 0.0F, std::plus{});
        constexpr double column = 32;
        constexpr double unit = 32;
        const double area = column * unit * (0.5 + (2 * 0.5 * 0.5 * 0.5) + 0.5 + (0.5 * 0.5 / 3) + (0.5 * 2 / 3));
        CHECK_THAT(covered, Catch::Matchers::WithinRel(area, 0.02));
    });
}

}
