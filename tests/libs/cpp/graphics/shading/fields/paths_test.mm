#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/dispatch.hxx"
#include "graphics/shading/fields/paths.h"
#include "testing/tolerance.hxx"

namespace {

using test::Tolerance;

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge {
    simd_double2 start;
    simd_double2 control;
    simd_double2 end;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rectangle(std::array<double, 2> low, std::array<double, 2> high) -> std::vector<simd_double2> {
    return {simd_double2{low[0], low[1]}, simd_double2{high[0], low[1]}, simd_double2{high[0], high[1]}, simd_double2{low[0], high[1]}};
}

auto outline(std::span<const simd_double2> corners) -> std::vector<Edge> {
    return std::views::indices(corners.size()) | std::views::transform([&](std::size_t at) {
        const auto next = corners[(at + 1UZ) % corners.size()];
        return Edge{.start = corners[at], .control = 0.5 * (corners[at] + next), .end = next};
    }) | std::ranges::to<std::vector>();
}

auto tree_of(std::span<const std::vector<Edge>> outlines, double seam) -> std::vector<std::byte> {
    const auto packed = [](simd_double2 at) static { return packed_float3{.x = static_cast<float>(at.x), .y = static_cast<float>(at.y), .z = 0}; };
    const auto leaves = std::views::indices(static_cast<std::uint32_t>(outlines.size()))
                        | std::views::transform([&](std::uint32_t shape) {
                              return outlines[shape] | std::views::transform([&, shape](const Edge& edge) {
                                  const simd_double2 leaving = 0.5 * (edge.start + edge.control);
                                  const simd_double2 arriving = 0.5 * (edge.control + edge.end);
                                  const simd_double2 middle = 0.5 * (leaving + arriving);
                                  const auto half = [&](simd_double2 start, simd_double2 control, simd_double2 end) {
                                      return field_tree_leaf{
                                          .start = packed(start),
                                          .start_along = 0,
                                          .control = packed(control),
                                          .end_along = 0,
                                          .end = packed(end),
                                          .source = shape,
                                          .widths = {},
                                          .shares = {0, 1},
                                          .contour = field_none
                                      };
                                  };
                                  return std::array{half(edge.start, leaving, middle), half(middle, arriving, edge.end)};
                              });
                          })
                        | std::views::join
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto count = static_cast<std::uint32_t>(leaves.size());
    std::vector<std::byte> held(field_outline_tree_size(count));
    field_outline_tree_write(leaves.data(), count, static_cast<float>(seam), static_cast<field_tree*>(__builtin_assume_aligned(held.data(), alignof(field_tree))));
    return held;
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "A point beside the border two units share lies inside its own", "[gpu][shading][paths]") {
    const std::vector outlines{outline(rectangle({0, 0}, {1, 1})), outline(rectangle({1, 0}, {2, 1}))};
    const std::vector points{packed_float3{.x = 0.9F, .y = 0.5F, .z = 0}, packed_float3{.x = 1.1F, .y = 0.5F, .z = 0}};
    const auto found = probe<field_nearest>("nearest_probe", points.size(), tree_of(outlines, 1e-6), points);
    std::ranges::for_each(std::views::zip(std::views::indices(2U), found), [](const auto& pair) static {
        const auto& [unit, answer] = pair;
        CAPTURE(unit);
        CHECK(answer.source == unit);
        CHECK(Tolerance{.absolute = 1e-5}(static_cast<double>(answer.distance), -0.1));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A point outside a shape stays outside where the shape is thinner than its seam or ends in a cusp", "[gpu][shading][paths]") {
    struct Row {
        std::vector<Edge> outline;
        packed_float3 point;
        double distance;
    };

    constexpr double seam = 0x1p-7;
    constexpr double thin = 0.5 * seam;
    const auto sliver = outline(rectangle({0, 0}, {10, thin}));
    const std::vector<Edge> cusp{
        {.start = {-1, -1}, .control = {-0.5, 0}, .end = {0, 0}}, {.start = {0, 0}, .control = {-0.5, 0}, .end = {-1, 1}}, {.start = {-1, 1}, .control = {-1, 0}, .end = {-1, -1}}
    };
    const std::vector<Edge> notch{
        {.start = {0, 0}, .control = {-0.5, 0}, .end = {-1, -1}},
        {.start = {-1, -1}, .control = {0, -1}, .end = {1, -1}},
        {.start = {1, -1}, .control = {1, 0}, .end = {1, 1}},
        {.start = {1, 1}, .control = {0, 1}, .end = {-1, 1}},
        {.start = {-1, 1}, .control = {-0.5, 0}, .end = {0, 0}}
    };
    const auto [shape, point, distance] = GENERATE_COPY(values<Row>({
        {sliver, {3.3F, 1, 0}, 1 - thin},
        {sliver, {3.3F, -1, 0}, 1},
        {sliver, {5, 1, 0}, 1 - thin},
        {sliver, {11, 1, 0}, std::hypot(1, 1 - thin)},
        {sliver, {11, 0, 0}, 1},
        {cusp, {0.1F, 0.05F, 0}, std::hypot(0.1, 0.05)},
        {cusp, {0.1F, -0.05F, 0}, std::hypot(0.1, 0.05)},
        {cusp, {0.1F, 0, 0}, 0.1},
        {notch, {0.1F, 0.05F, 0}, -std::hypot(0.1, 0.05)},
        {notch, {0.1F, -0.05F, 0}, -std::hypot(0.1, 0.05)},
        {notch, {0.1F, 0, 0}, -0.1},
    }));
    CAPTURE(point.x, point.y);
    const auto found = probe<field_nearest>("nearest_probe", 1, tree_of(std::array{shape}, seam), std::vector{point}).front();
    CHECK(Tolerance{.absolute = 1e-5}(static_cast<double>(found.distance), distance));
}

}
