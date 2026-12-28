#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "graphics/shading/dispatch.hpp"
#include "graphics/shading/parameter.h"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/fields/coverage.h"
}

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float inf = std::numeric_limits<float>::infinity();

// --- [FIXTURES] ------------------------------------------------------------------------

struct Field_record {
    metal_step_header header;
    metal_field_instruction_parameters instruction;
    std::uint32_t reserved;
};

static_assert(sizeof(Field_record) == 80 && offsetof(Field_record, instruction) == 16 && offsetof(Field_record, reserved) == 76);

constexpr auto primitive =
    [](metal_distance_field_code operation, std::array<float, 4> first = {}, std::array<float, 4> second = {}, std::array<std::array<float, 2>, 3> frame = {{{1, 0}, {0, 1}, {0, 0}}}) static {
        return metal_field_instruction_parameters{
            .operation = operation, .frame = std::bit_cast<metal_packed_float3x2>(frame), .first = std::bit_cast<packed_float4>(first), .second = std::bit_cast<packed_float4>(second)
        };
    };

constexpr auto record = [](metal_field_instruction_parameters instruction) static {
    return Field_record{.header = {.stride = sizeof(Field_record), .reserved = {}}, .instruction = instruction, .reserved = 0};
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Signed-distance primitives agree with hand-constructed boundaries and widths", "[gpu][shading][fields]") {
    const float heart_scale = 2.0F / (0.25F + (std::numbers::sqrt2_v<float> / 4.0F));
    const float heart_middle = (0.75F + (std::numbers::sqrt2_v<float> / 4.0F)) * heart_scale / 2.0F;
    const float squircle_diagonal = 2.0F * std::pow(0.5F, 0.25F);
    const float triangle_inradius = 8.0F / (4.0F + std::sqrt(13.0F) + std::sqrt(5.0F));
    const float rounded_corner_gap = 0.5F * triangle_inradius * ((1.0F / std::sin(std::atan(2.0F / 3.0F) / 2.0F)) - 1.0F);
    const auto cases = std::to_array<std::tuple<metal_field_instruction_parameters, std::array<float, 2>, std::array<float, 2>>>(
        {{primitive(metal_distance_field_code_ellipse, {2, 2, 2, 0}), {3, 0}, {1, 4}},
            {primitive(metal_distance_field_code_ellipse, {2, 2, 2, 0}), {0, 0}, {-2, 4}},
            {primitive(metal_distance_field_code_ellipse, {2, 2, 1, 0}), {1.5F, 1.5F}, {float(1 / std::numbers::sqrt2), 4}},
            {primitive(metal_distance_field_code_ellipse, {2, 3, 0.5F, 0}), {2, 0}, {0, 4}},
            {primitive(metal_distance_field_code_ellipse, {2, 3, 4, 0}), {0, 3}, {0, 4}},
            {primitive(metal_distance_field_code_ellipse, {2, 2, 0.5F, 0}), {0.5F, 0.5F}, {0, 4}},
            {primitive(metal_distance_field_code_ellipse, {2, 2, 4, 0}), {squircle_diagonal, squircle_diagonal}, {0, 4}},
            {primitive(metal_distance_field_code_box, {3, 2, 0, 0}), {4, 3}, {std::numbers::sqrt2_v<float>, 4}},
            {primitive(metal_distance_field_code_box, {3, 2, 0.5F, 0}), {3, 2}, {float(std::numbers::sqrt2 - 1), 4}},
            {primitive(metal_distance_field_code_polygon, {2, 2, 4, 0}), {0, 2}, {0, float(2 + std::numbers::sqrt2)}},
            {primitive(metal_distance_field_code_polygon, {2, 2, 4, 0.5F}), {0.5F, 0.5F}, {0, float(2 + (std::numbers::sqrt2 / 2))}},
            {primitive(metal_distance_field_code_polygon, {2, 2, 4, 0}, {0.25F, 0, 0, 0}), {0, 0}, {float(-0.5 - (1.5 / std::numbers::sqrt2)), float(2 + std::numbers::sqrt2)}},
            {primitive(metal_distance_field_code_ring, {2, 2, 2, 0.5F}), {1.5F, 0}, {-0.5F, 1}},
            {primitive(metal_distance_field_code_ring, {2, 2, 2, 0.5F}), {0, 0}, {1, 1}},
            {primitive(metal_distance_field_code_cross, {3, 2, 0.5F, 0}), {2, 0}, {-1, 2}},
            {primitive(metal_distance_field_code_cross, {3, 2, 0.5F, 0}), {2, 2}, {1, 2}},
            {primitive(metal_distance_field_code_heart, {2, 2, 0, 0}), {0, -heart_middle}, {0, float(std::numbers::sqrt2 / 2) * heart_scale}},
            {primitive(metal_distance_field_code_heart, {2, 2, 0, 0}),
                {0, -heart_middle + (0.25F * heart_scale)},
                {-0.25F * heart_scale / std::numbers::sqrt2_v<float>, float(std::numbers::sqrt2 / 2) * heart_scale}},
            {primitive(metal_distance_field_code_triangle, {2, 1, 0.5F, 0}), {0, -1.25F}, {0.25F, 2}},
            {primitive(metal_distance_field_code_triangle, {2, 1, 0.5F, 0.5F}), {-2, -1}, {rounded_corner_gap, 2}},
            {primitive(metal_distance_field_code_capsule, {-2, 0, 2, 0}, {1, 1, 0, 0}), {0, 2}, {1, 2}},
            {primitive(metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}), {-5, 0}, {1, 4}},
            {primitive(metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}), {0, 2}, {float((0.5 * std::sqrt(15.0)) - 1.5), float(3 + (1 / std::sqrt(15.0)))}},
            {primitive(metal_distance_field_code_capsule, {0, 0, 0, 0}, {2, 1, 0, 0}), {0, 3}, {1, 4}}});
    const auto instructions = std::ranges::to<std::vector<metal_field_instruction_parameters>>(cases | std::views::elements<0>);
    const auto points = std::ranges::to<std::vector<std::array<float, 2>>>(cases | std::views::elements<1>);
    const auto actual = probe<std::array<float, 2>>("primitive_probe", cases.size(), instructions, points);
    std::ranges::for_each(std::views::zip(cases, actual), [](const auto& entry) static {
        const auto [geometry, got] = entry;
        const auto [instruction, point, expected] = geometry;
        CAPTURE(instruction.operation, point, expected);
        CHECK_THAT(got, Catch::Matchers::RangeEquals(expected, test::Tolerance{3e-5}));
    });
}

TEST_CASE_METHOD(shading::Probes, "Smoothed field boundaries minimize the weighted distances while preserving the surviving widths", "[gpu][shading][fields]") {
    constexpr std::array distances{-0.75F, -0.25F, 0.0F, 0.5F};
    constexpr std::array weights{0.0F, 0.5F, 1.0F};
    constexpr auto stride = distances.size() * weights.size();
    const auto rows = std::views::indices(distances.size() * stride) | std::views::transform([&](std::size_t index) {
        return std::array{distances[index / stride], distances[index / weights.size() % distances.size()], weights[index % weights.size()]};
    });
    const auto fields = rows | std::views::transform([](const auto& row) static { return std::array{std::get<0>(row), 2.0F, std::get<1>(row), 4.0F}; }) | std::ranges::to<std::vector>();
    const auto amounts = rows | std::views::elements<2> | std::ranges::to<std::vector<float>>();
    const auto actual = probe<std::array<float, 2>, magic_enum::enum_values<shading_csg_case>()>("csg_probe", fields.size(), fields, amounts);
    std::ranges::for_each(actual.zip(fields, amounts), [](const auto& observation) static {
        const auto& [field, smoothing, inverted, joined, difference, intersection, morph] = observation;
        const auto [first_distance, first_width, second_distance, second_width] = field;
        CAPTURE(first_distance, second_distance, smoothing);
        const auto envelope = [smoothing](float left, float right) {
            return std::ranges::min(std::views::indices(9) | std::views::transform([=](int step) {
                const float t = float(step) / 8;
                return std::lerp(left, right, t) - smoothing * t * (1 - t);
            }));
        };
        CHECK(inverted == std::array{-first_distance, inf});
        CHECK(joined == std::array{envelope(first_distance, second_distance), second_distance <= std::max(first_distance, 0.0F) ? second_width : first_width});
        CHECK(difference == std::array{-envelope(-first_distance, second_distance), first_width});
        CHECK(intersection == std::array{-envelope(-first_distance, -second_distance), first_width});
        CHECK(morph == std::array{std::lerp(first_distance, second_distance, smoothing), std::lerp(first_width, second_width, smoothing)});
    });
}

TEST_CASE_METHOD(shading::Probes, "A morph from an empty field reaches a finite surface only at the final endpoint", "[gpu][shading][fields]") {
    constexpr std::array field{inf, 0.0F, -1.0F, 2.0F};
    constexpr std::array amounts{0.0F, 0.5F, 1.0F};
    const auto results = probe<std::array<float, 2>, std::array{shading_csg_case_morph}>("csg_probe", amounts.size(), std::array{field, field, field}, amounts);
    std::ranges::for_each(std::views::zip(amounts, results), [](const auto& row) static {
        const auto [amount, result] = row;
        CAPTURE(amount);
        CHECK(result == std::array{amount == 1.0F ? -1.0F : inf, amount * 2.0F});
    });
}

TEST_CASE_METHOD(shading::Probes, "At full stack depth every translated disc contributes to the signed distance of the union", "[gpu][shading][fields]") {
    constexpr auto depth = static_cast<int>(metal_field_limit_stack);
    constexpr int spacing = 3;
    constexpr int stretch = 2;
    constexpr int subdivisions = 4;
    const auto leaves = std::views::indices(depth) | std::views::transform([](int leaf) static {
        return record(primitive(metal_distance_field_code_ellipse, {1, 1, 2, 0}, {}, {{{stretch, 0}, {0, 1}, {float(-spacing * leaf), 0}}}));
    });
    const auto records = std::views::concat(leaves, std::views::repeat(record(primitive(metal_distance_field_code_union)), depth - 1)) | std::ranges::to<std::vector>();
    const std::array program{metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = depth}};
    const auto points = std::views::iota(-subdivisions, (depth - 1) * spacing * subdivisions / stretch + subdivisions + 1)
                        | std::views::transform([](int x) static { return std::views::iota(-2, 3) | std::views::transform([x](int y) { return std::array{float(x) / subdivisions, float(y)}; }); })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto actual = probe<std::array<float, 3>>("field_vm_probe", points.size(), records, program, points);
    std::ranges::for_each(std::views::zip(points, actual), [](const auto& entry) static {
        const auto [point, got] = entry;
        const float x = stretch * point[0];
        const auto nearest = std::clamp(std::round(x / spacing), 0.0F, float(depth - 1));
        const float distance = std::hypot(x - spacing * nearest, point[1]) - 1;
        CAPTURE(point);
        CHECK_THAT(got | std::views::take(2), Catch::Matchers::RangeEquals(std::array<float, 2>{distance, 2}, test::Tolerance{2e-6}));
    });
}

TEST_CASE_METHOD(shading::Probes, "The way along an outline measures its length through a continuous corner", "[gpu][shading][fields]") {
    constexpr std::array rectangle{60.0F, 40.0F, 16.0F, 1.0F};
    constexpr double extent = 16.0 * 1.52866495;
    constexpr double exponent = 3.2588473;
    constexpr int steps = 4096;
    constexpr int stride = 128;
    const auto outline = std::views::indices(steps + 1) | std::views::transform([](int step) static {
        const double turn = std::numbers::pi / 2.0 * step / steps;
        const double across = std::abs(std::sin(turn));
        const double up = std::abs(std::cos(turn));
        const double reach = extent * std::pow(std::pow(across, exponent) + std::pow(up, exponent), -1.0 / exponent);
        return std::array{rectangle[0] - extent + (reach * across), rectangle[1] - extent + (reach * up)};
    }) | std::ranges::to<std::vector>();
    const auto pieces = std::views::indices(steps)
                        | std::views::transform([&](int step) { return std::hypot(outline[step + 1][0] - outline[step][0], outline[step + 1][1] - outline[step][1]); })
                        | std::ranges::to<std::vector>();
    std::vector<double> passed(pieces.size());
    std::exclusive_scan(pieces.begin(), pieces.end(), passed.begin(), rectangle[0] - extent);
    const auto points = outline | std::views::take(steps) | std::views::stride(stride) | std::views::transform([](const auto& point) static {
        return std::array{float(point[0]), -float(point[1])};
    }) | std::ranges::to<std::vector>();
    const auto actual = probe<std::array<float, 4>>("outline_probe", points.size(), std::array{rectangle}, points);
    std::ranges::for_each(std::views::zip(points, passed | std::views::stride(stride), actual), [](const auto& entry) static {
        const auto& [point, expected, got] = entry;
        CAPTURE(point);
        CHECK_THAT(double(got[0]), WithinAbs(expected, 0.01));
    });
}

TEST_CASE_METHOD(shading::Probes, "Shapes joined in any order share one outline and one mixture", "[gpu][shading][fields]") {
    constexpr std::array near{3.0F, 0.0F, 2.0F, 0.25F};
    constexpr std::array middle{0.0F, 4.0F, 2.0F, 0.5F};
    constexpr std::array far{-3.0F, -4.0F, 2.0F, 1.0F};
    constexpr std::array orders{near, middle, far, far, near, middle, middle, far, near};
    const auto joined = probe<std::array<float, 2>>("join_probe", 3, orders, std::array{8.0F});
    CHECK(joined[0][0] < 1.0F);
    CHECK_THAT(joined[1], Catch::Matchers::RangeEquals(joined[0], test::Tolerance{1e-5}));
    CHECK_THAT(joined[2], Catch::Matchers::RangeEquals(joined[0], test::Tolerance{1e-5}));
    const auto apart = probe<std::array<float, 2>>("join_probe", 3, orders, std::array{0.0F});
    CHECK(std::ranges::all_of(apart, [](std::array<float, 2> nearest) static { return nearest == std::array{1.0F, 0.25F}; }));
}

TEST_CASE_METHOD(shading::Probes, "Outlines that run together stay where they are when they join", "[gpu][shading][fields]") {
    constexpr std::array disc{3.0F, 4.0F, 2.0F, 0.5F};
    const auto joined = probe<std::array<float, 2>>("join_probe", 1, std::array{disc, disc, disc}, std::array{8.0F});
    CHECK_THAT(joined.front(), Catch::Matchers::RangeEquals(std::array{3.0F, 0.5F}, test::Tolerance{1e-5}));
}

TEST_CASE_METHOD(shading::Probes, "A pulse seen through a pixel is the average of its level over that pixel", "[gpu][shading][fields]") {
    constexpr periodic_pulse pulse{.rise = 0.1F, .hold = 0.2F, .fall = 0.4F};
    constexpr int samples = 4096;
    constexpr std::array<std::array<float, 2>, 7> rows{{{0.0F, 0.0F}, {-0.15F, 0.0F}, {0.3F, 0.0F}, {0.3F, 0.25F}, {0.9F, 0.6F}, {2.4F, 1.0F}, {0.2F, 3.5F}}};
    const auto actual = probe<float>("pulse_probe", rows.size(), std::array{pulse}, rows);
    std::ranges::for_each(std::views::zip(rows, actual), [&](const auto& entry) {
        const auto& [row, got] = entry;
        const auto [turns, footprint] = row;
        CAPTURE(turns, footprint);
        const auto levels = std::views::indices(samples) | std::views::transform([=](int sample) { return double(pulse_level(pulse, turns + footprint * ((float(sample) + 0.5F) / samples - 0.5F))); });
        CHECK_THAT(double(got), WithinAbs(std::ranges::fold_left(levels, 0.0, std::plus{}) / samples, 5e-4));
    });
}

TEST_CASE_METHOD(shading::Probes, "A program repeats a figure over a pattern and draws its outline as a line", "[gpu][shading][fields]") {
    constexpr std::array<float, 2> middle{2.0F, 3.0F};
    const std::array records{
        record(primitive(metal_distance_field_code_repeated, {}, {1, 0, 1, 0}, {{{10, 0}, {0, 10}, middle}})),
        record(primitive(metal_distance_field_code_ellipse, {1, 1, 2, 0}, {}, {{{1, 0}, {0, 1}, {-middle[0], -middle[1]}}})),
        record(primitive(metal_distance_field_code_banded, {0.5F, 0, 0, 0}))
    };
    const std::array program{metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = 1}};
    constexpr std::array<std::array<float, 2>, 4> points{{{2, 3}, {23, 33}, {-6.5F, 3}, {12, -5}}};
    constexpr std::array<std::array<float, 2>, 4> expected{{{0.75F, 0.5F}, {-0.25F, 0.5F}, {0.25F, 0.5F}, {0.75F, 0.5F}}};
    const auto actual = probe<std::array<float, 3>>("field_vm_probe", points.size(), records, program, points);
    std::ranges::for_each(std::views::zip(points, expected, actual), [](const auto& entry) static {
        const auto& [point, wanted, got] = entry;
        CAPTURE(point);
        CHECK_THAT(got | std::views::take(2), Catch::Matchers::RangeEquals(wanted, test::Tolerance{1e-5}));
    });
}

TEST_CASE_METHOD(shading::Probes, "A repeat inside a repeat stands in each copy, and the steps after it return to that copy", "[gpu][shading][fields]") {
    const auto disc = [](std::array<float, 2> middle, float radius) {
        return record(primitive(metal_distance_field_code_ellipse, {radius, radius, 2, 0}, {}, {{{1, 0}, {0, 1}, {-middle[0], -middle[1]}}}));
    };
    const std::array records{
        record(primitive(metal_distance_field_code_repeated, {}, {1, 0, 4, 0}, {{{20, 0}, {0, 20}, {0, 0}}})),
        record(primitive(metal_distance_field_code_repeated, {}, {4, 0, 1, 0}, {{{0, 0}, {0, 0}, {5, 0}}})),
        disc({5, 0}, 1),
        disc({0, 0}, 2),
        record(primitive(metal_distance_field_code_union))
    };
    const std::array program{metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = 2}};
    constexpr std::array<std::array<float, 2>, 5> points{{{5, 0}, {0, 5}, {20, 25}, {40, 20}, {-23.5F, 0}}};
    constexpr std::array distances{-1.0F, -1.0F, -1.0F, -2.0F, 0.5F};
    const auto actual = probe<std::array<float, 3>>("field_vm_probe", points.size(), records, program, points);
    std::ranges::for_each(std::views::zip(points, distances, actual), [](const auto& entry) static {
        const auto& [point, distance, got] = entry;
        CAPTURE(point);
        CHECK_THAT(double(got[0]), WithinAbs(distance, 1e-4));
    });
}

TEST_CASE_METHOD(shading::Probes, "A cut thinner than a pixel takes away its own width of ink", "[gpu][shading][fields]") {
    constexpr float half_width = 0.05F;
    const std::array records{
        record(primitive(metal_distance_field_code_box, {20, 20, 0, 0})),
        record(primitive(metal_distance_field_code_box, {half_width, 30, 0, 0})),
        record(primitive(metal_distance_field_code_difference))
    };
    const std::array program{metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = 2}};
    constexpr std::array<std::array<float, 2>, 3> points{{{0, 0}, {0.25F, 0}, {3, 0}}};
    const auto actual = probe<std::array<float, 3>>("field_vm_probe", points.size(), records, program, points);
    CHECK_THAT(double(actual[0][2]), WithinAbs(1.0 - (2.0 * half_width), 1e-4));
    CHECK_THAT(double(actual[1][2]), WithinAbs(1.0 - (2.0 * half_width), 1e-4));
    CHECK_THAT(double(actual[2][2]), WithinAbs(1.0, 1e-4));
}

TEST_CASE_METHOD(shading::Probes, "A figure smaller than a pixel lays down its own area of ink", "[gpu][shading][fields]") {
    constexpr int side = 48;
    constexpr float step = 0.0625F;
    const auto points = std::views::indices(side * side)
                        | std::views::transform([](int at) static { return std::array{(float(at % side) - 23.5F) * step, (float(at / side) - 23.5F) * step}; })
                        | std::ranges::to<std::vector>();
    const auto size = GENERATE(0.1F, 0.25F, 0.5F, 0.75F, 1.0F);
    const auto [kind, band, share] = GENERATE(std::tuple{shading_figure_box, 0.0F, 4.0},
        std::tuple{shading_figure_disc, 0.0F, std::numbers::pi},
        std::tuple{shading_figure_cross, 0.2F, 1.44},
        std::tuple{shading_figure_ring, 0.2F, 0.36 * std::numbers::pi});
    CAPTURE(size, kind);
    const auto covered = probe<float>("figure_probe", points.size(), std::array{shading_figure_input{.extent = size, .band = band, .kind = kind}}, points);
    const double ink = std::ranges::fold_left(covered, 0.0, std::plus{}) * double{step} * double{step};
    CHECK_THAT(ink, Catch::Matchers::WithinRel(double{size} * double{size} * share, 0.05));
}

TEST_CASE_METHOD(shading::Probes, "Halftone screens distribute thresholds uniformly over their unit cells", "[gpu][shading][fields]") {
    constexpr std::uint32_t side = 256;
    constexpr std::size_t area = std::size_t{side} * std::size_t{side};
    constexpr auto spots = magic_enum::enum_count<metal_spot_function_code>();
    constexpr double coverage = (0.55 - 0.1) / (1.0 - 0.1);
    const auto actual = probe<std::array<float, 2>>("spot_probe", spots * area, std::array{side});
    std::ranges::for_each(std::views::indices(spots), [&](std::size_t spot) {
        const auto cell = std::span{actual}.subspan(spot * area, area);
        CAPTURE(static_cast<metal_spot_function_code>(spot));
        REQUIRE(std::ranges::all_of(cell, [](std::array<float, 2> sample) { return sample[0] >= 0.0F && sample[0] <= 1.000001F && sample[1] >= 0.0F && sample[1] <= 1.0F; }));
        std::ranges::for_each(std::array{0.1, 0.25, 0.5, 0.75, 0.9}, [cell](double level) {
            CAPTURE(level);
            CHECK_THAT(double(std::ranges::count_if(cell, [level](std::array<float, 2> sample) { return double(sample[0]) < level; })) / double(area), WithinAbs(level, 0.008));
        });
        CHECK_THAT(std::ranges::fold_left(cell | std::views::transform([](std::array<float, 2> sample) { return double(sample[1]); }), 0.0, std::plus{}) / double(area), WithinAbs(coverage, 0.008));
    });
}

}
