#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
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
#include <utility>
#include <vector>

#include "columns.hpp"
#include "graphics/session/session.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/charts/frame.h"
#include "graphics/charts/series.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
}

namespace graphics::charts {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;

struct Line {
    std::vector<vector_joint> joints;
    std::vector<float> distances;
    std::vector<vector_ribbon> runs;
};

auto over(float lowest, float highest) -> chart_frame {
    return {.across = value_scale_between(lowest, highest), .up = value_scale_between(-1, 1), .origin = {0, 64}, .extent = {128, -64}, .sweep = 1};
}

auto buckets_of(const chart_frame& frame) -> chart_buckets { return chart_buckets_over(frame, 1, chart_most_buckets, 0); }

template <typename Item>
auto reduced(const Operation_stage& stage, const chart_frame& frame, const std::vector<float>& samples, chart_series_role role, std::size_t count) -> std::vector<Item> {
    const id<MTLBuffer> numbers = stage.buffer(samples);
    const chart_series series{.across = {.scalar = chart_scalar_row}, .up = column(numbers), .rows = static_cast<std::uint32_t>(samples.size()), .anchored = 1};
    const vector_ribbon line{.stroke = 5, .beneath = 6, .paint = 7, .beneath_paint = 8, .identity = 9};
    return stage.items<Item>(chart_series_plan, chart_series_drawing{.frame = frame, .buckets = buckets_of(frame), .count = 1, .series = &series, .lines = &line}, role, count, {}, {numbers});
}

auto lined(const Operation_stage& stage, const chart_frame& frame, const std::vector<float>& samples) -> Line {
    const auto joints = std::size_t{buckets_of(frame).count} * chart_joints_per_bucket;
    auto runs = reduced<vector_ribbon>(stage, frame, samples, chart_series_role_runs, chart_series_runs(buckets_of(frame)));
    runs.resize(reduced<std::uint32_t>(stage, frame, samples, chart_series_role_counts, 3U).front());
    return {
        .joints = reduced<vector_joint>(stage, frame, samples, chart_series_role_joints, joints),
        .distances = reduced<float>(stage, frame, samples, chart_series_role_distances, joints),
        .runs = std::move(runs)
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
    const Operation_stage stage{1U, 1U};
    const auto frame = over(700, 3300);
    const auto samples = noise(5000);
    const auto plan = buckets_of(frame);
    const auto buckets = reduced<chart_bucket>(stage, frame, samples, chart_series_role_buckets, plan.count);
    std::ranges::for_each(std::views::indices(plan.count) | std::views::drop(1) | std::views::take(plan.count - 2U), [&](std::uint32_t at) {
        const auto& bucket = buckets[at];
        const float start = (plan.first + static_cast<float>(at)) * plan.size;
        const auto own = samples | std::views::drop(static_cast<std::ptrdiff_t>(start)) | std::views::take(static_cast<std::ptrdiff_t>(plan.size));
        CAPTURE(at, start, plan.size);
        REQUIRE(bucket.rows == static_cast<std::uint32_t>(plan.size));
        CHECK(bucket.least.up == std::ranges::min(own));
        CHECK(bucket.most.up == std::ranges::max(own));
        CHECK(samples[bucket.least.row] == bucket.least.up);
        CHECK(bucket.first.across == start);
        CHECK(bucket.last.across == start + plan.size - 1);
    });
}

TEST_CASE("A page wider than the most buckets takes coarser ones") {
    const chart_frame wide{.across = value_scale_between(0, 1e6F), .up = value_scale_between(-1, 1), .extent = {20000, -64}, .sweep = 1};
    CHECK(chart_buckets_over(wide, 1, 4096, 0).count <= 4096U);
}

TEST_CASE("A missing sample parts a line, and a sample alone keeps a part of its own", "[gpu]") {
    constexpr float missing = std::numeric_limits<float>::quiet_NaN();
    const Operation_stage stage{1U, 1U};
    const auto line = lined(stage, over(0, 6), {0, 0.5F, missing, -0.5F, missing, 0.25F, 0.75F});
    const auto last = [](const vector_ribbon& run) static { return run.end.share > 0 ? run.end.piece + 1U : run.end.piece; };
    const auto ends = line.runs
                      | std::views::transform([&](const vector_ribbon& run) { return std::array{line.joints[run.start.piece].values.y, line.joints[last(run)].values.y}; })
                      | std::ranges::to<std::vector>();
    REQUIRE(ends == std::vector{std::array{0.0F, 0.5F}, std::array{-0.5F, -0.5F}, std::array{0.25F, 0.75F}});
    CHECK(std::ranges::all_of(line.runs, [](const vector_ribbon& run) static { return run.stroke == 5U && run.paint == 7U && run.identity == 9U; }));
    CHECK_THAT(line.distances[last(line.runs.back())], Catch::Matchers::WithinRel(2 * std::hypot(128.0F / 6, 16.0F), 1e-3F));
}

TEST_CASE("A sample keeps its place in the dashes and grain of its line while the chart pans", "[gpu]") {
    Operation_stage stage{1U, 1U};
    stage.stream.reset(graphics_stream_create());
    const auto samples = noise(5000);
    const auto resting = lined(stage, over(700, 1980), samples);
    const auto panned = lined(stage, over(733, 2013), samples);
    const auto distance = [](const Line& line, float row) static {
        const auto found = std::ranges::find(line.joints, row, [](const vector_joint& joint) static { return joint.values.z; });
        REQUIRE(found != line.joints.end());
        return line.distances[static_cast<std::size_t>(std::ranges::distance(line.joints.begin(), found))];
    };
    const float row = resting.joints[resting.joints.size() / 4].values.z;
    CHECK_THAT(distance(panned, row), Catch::Matchers::WithinRel(distance(resting, row), 1e-4F));
}

TEST_CASE("The band between a series and a level covers the area between them", "[gpu]") {
    const auto frame = over(0, 4);
    const auto plan = buckets_of(frame);
    const Operation_stage stage{1U, 1U};
    const auto buckets = reduced<chart_bucket>(stage, frame, {0.5F, 0.5F, -0.5F, -0.5F, 1.0F}, chart_series_role_buckets, plan.count);
    const chart_band band{
        .frame = frame,
        .page = chart_page_flat(128, 64, shading_color_encoding{}),
        .buckets = plan,
        .colors = {.knots = {.count = 1}, .blend = field_blend_linear},
        .scale = value_scale_between(-1, 1),
        .upper = 0,
        .lower = chart_series_none,
        .level = 0,
        .opacity = 1
    };
    imaging::with_image(128U, 64U, [&](const imaging::Image& image) {
        const id<MTLTexture> colors = test::metal::checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
        const id<MTLBuffer> settings = image.uniform(band);
        const id<MTLBuffer> knots = image.uniform(field_knot{.at = 0, .value = {1, 1, 1, 1}});
        const std::array<test::metal::Step, 1> steps{test::metal::Render_pass{
            .colors = {{.texture = colors}},
            .draws = {
                {.vertex_entry = "chart_band_vertex",
                    .fragment_entry = "chart_band_fragment",
                    .vertex_buffers = {{.index = 0, .buffer = settings}},
                    .fragment_buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = test::metal::checked(image.gpu.upload(buckets))}, {.index = 2, .buffer = knots}},
                    .targets = {{}},
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4}
            }
        }};
        const float covered = std::ranges::fold_left(image.read(colors, steps) | std::views::transform([](const std::array<float, 4>& pixel) static { return pixel[3]; }), 0.0F, std::plus{});
        constexpr double cell = 32.0 * 32.0;
        CHECK_THAT(covered, Catch::Matchers::WithinRel(cell * (0.5 + 0.25 + 0.5 + 1.0 / 12 + 1.0 / 3), 0.02));
    });
}

}
