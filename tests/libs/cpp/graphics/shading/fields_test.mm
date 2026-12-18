#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/fields.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using shading::probe;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float inf = std::numeric_limits<float>::infinity();
constexpr std::array csg_cases{shading_csg_case_inverted, shading_csg_case_union, shading_csg_case_difference, shading_csg_case_intersection, shading_csg_case_morph};

// --- [MODELS] --------------------------------------------------------------------------

struct Field_record {
    metal_step_header header;
    metal_field_instruction_parameters instruction;
    std::uint32_t reserved;
};

static_assert(sizeof(Field_record) == 80 && offsetof(Field_record, instruction) == 16 && offsetof(Field_record, reserved) == 76);

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto primitive =
    [](metal_distance_field_code code, std::array<float, 4> first = {}, std::array<float, 4> second = {}, std::array<std::array<float, 2>, 3> frame = {{{1, 0}, {0, 1}, {0, 0}}}) static {
        return metal_field_instruction_parameters{
            .code = code, .frame = std::bit_cast<metal_packed_float3x2>(frame), .first = std::bit_cast<packed_float4>(first), .second = std::bit_cast<packed_float4>(second)
        };
    };

constexpr auto record = [](metal_field_instruction_parameters instruction) static {
    return Field_record{.header = {.stride = sizeof(Field_record), .reserved = {}}, .instruction = instruction, .reserved = 0};
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Signed-distance primitives agree with hand-constructed boundaries and widths", "[gpu][shading][fields]") {
    const float heart_scale = 2.0F / (0.25F + (std::numbers::sqrt2_v<float> / 4.0F));
    const float heart_middle = (0.75F + (std::numbers::sqrt2_v<float> / 4.0F)) * heart_scale / 2.0F;
    const float squircle_diagonal = 2.0F * std::pow(0.5F, 0.25F);
    const float triangle_inradius = 8.0F / (4.0F + std::sqrt(13.0F) + std::sqrt(5.0F));
    const float rounded_corner_gap = 0.5F * triangle_inradius * ((1.0F / std::sin(std::atan(2.0F / 3.0F) / 2.0F)) - 1.0F);
    const auto cases = std::array{
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 2, 2, 0}), std::array<float, 2>{3, 0}, std::array<float, 2>{1, 4}},
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 2, 2, 0}), std::array<float, 2>{0, 0}, std::array<float, 2>{-2, 4}},
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 2, 1, 0}), std::array<float, 2>{1.5F, 1.5F}, std::array<float, 2>{float(1 / std::numbers::sqrt2), 4}},
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 3, 0.5F, 0}), std::array<float, 2>{2, 0}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 3, 4, 0}), std::array<float, 2>{0, 3}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 2, 0.5F, 0}), std::array<float, 2>{0.5F, 0.5F}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(metal_distance_field_code_ellipse, {2, 2, 4, 0}), std::array<float, 2>{squircle_diagonal, squircle_diagonal}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(metal_distance_field_code_box, {3, 2, 0, 0}), std::array<float, 2>{4, 3}, std::array<float, 2>{std::numbers::sqrt2_v<float>, 4}},
        std::tuple{primitive(metal_distance_field_code_box, {3, 2, 0.5F, 0}), std::array<float, 2>{3, 2}, std::array<float, 2>{float(std::numbers::sqrt2 - 1), 4}},
        std::tuple{primitive(metal_distance_field_code_polygon, {2, 2, 4, 0}), std::array<float, 2>{0, 2}, std::array<float, 2>{0, float(2 + std::numbers::sqrt2)}},
        std::tuple{primitive(metal_distance_field_code_polygon, {2, 2, 4, 0.5F}), std::array<float, 2>{0.5F, 0.5F}, std::array<float, 2>{0, float(2 + (std::numbers::sqrt2 / 2))}},
        std::tuple{
            primitive(metal_distance_field_code_polygon, {2, 2, 4, 0}, {0.25F, 0, 0, 0}),
            std::array<float, 2>{0, 0},
            std::array<float, 2>{float(-0.5 - (1.5 / std::numbers::sqrt2)), float(2 + std::numbers::sqrt2)}
        },
        std::tuple{primitive(metal_distance_field_code_ring, {2, 2, 2, 0.5F}), std::array<float, 2>{1.5F, 0}, std::array<float, 2>{-0.5F, 1}},
        std::tuple{primitive(metal_distance_field_code_ring, {2, 2, 2, 0.5F}), std::array<float, 2>{0, 0}, std::array<float, 2>{1, 1}},
        std::tuple{primitive(metal_distance_field_code_cross, {3, 2, 0.5F, 0}), std::array<float, 2>{2, 0}, std::array<float, 2>{-1, 2}},
        std::tuple{primitive(metal_distance_field_code_cross, {3, 2, 0.5F, 0}), std::array<float, 2>{2, 2}, std::array<float, 2>{1, 2}},
        std::tuple{primitive(metal_distance_field_code_heart, {2, 2, 0, 0}), std::array<float, 2>{0, -heart_middle}, std::array<float, 2>{0, float(std::numbers::sqrt2 / 2) * heart_scale}},
        std::tuple{
            primitive(metal_distance_field_code_heart, {2, 2, 0, 0}),
            std::array<float, 2>{0, -heart_middle + (0.25F * heart_scale)},
            std::array<float, 2>{-0.25F * heart_scale / std::numbers::sqrt2_v<float>, float(std::numbers::sqrt2 / 2) * heart_scale}
        },
        std::tuple{primitive(metal_distance_field_code_triangle, {2, 1, 0.5F, 0}), std::array<float, 2>{0, -1.25F}, std::array<float, 2>{0.25F, 2}},
        std::tuple{primitive(metal_distance_field_code_triangle, {2, 1, 0.5F, 0.5F}), std::array<float, 2>{-2, -1}, std::array<float, 2>{rounded_corner_gap, 2}},
        std::tuple{primitive(metal_distance_field_code_capsule, {-2, 0, 2, 0}, {1, 1, 0, 0}), std::array<float, 2>{0, 2}, std::array<float, 2>{1, 2}},
        std::tuple{primitive(metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}), std::array<float, 2>{-5, 0}, std::array<float, 2>{1, 4}},
        std::tuple{
            primitive(metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}),
            std::array<float, 2>{0, 2},
            std::array<float, 2>{float((0.5 * std::sqrt(15.0)) - 1.5), float(3 + (1 / std::sqrt(15.0)))}
        },
        std::tuple{primitive(metal_distance_field_code_capsule, {0, 0, 0, 0}, {2, 1, 0, 0}), std::array<float, 2>{0, 3}, std::array<float, 2>{1, 4}}
    };
    const auto instructions = std::ranges::to<std::vector<metal_field_instruction_parameters>>(cases | std::views::elements<0>);
    const auto points = std::ranges::to<std::vector<std::array<float, 2>>>(cases | std::views::elements<1>);
    const auto actual = probe<std::array<float, 2>>("primitive_probe", cases.size(), instructions, points);
    std::ranges::for_each(std::views::zip(cases, actual), [](const auto& entry) static {
        const auto [geometry, got] = entry;
        const auto [instruction, point, expected] = geometry;
        CAPTURE(instruction.code, point, expected);
        CHECK_THAT(got, Catch::Matchers::RangeEquals(expected, test::Tolerance{3e-5}));
    });
}

TEST_CASE("Smoothed field boundaries minimize the weighted distances while preserving the surviving widths", "[gpu][shading][fields]") {
    constexpr std::array distances{-0.75F, -0.25F, 0.0F, 0.5F};
    constexpr std::array weights{0.0F, 0.5F, 1.0F};
    constexpr auto stride = distances.size() * weights.size();
    const auto rows = std::views::indices(distances.size() * stride) | std::views::transform([&](std::size_t index) {
        return std::array{distances[index / stride], distances[index / weights.size() % distances.size()], weights[index % weights.size()]};
    });
    const auto fields = rows | std::views::transform([](const auto& row) static { return std::array{std::get<0>(row), 2.0F, std::get<1>(row), 4.0F}; }) | std::ranges::to<std::vector>();
    const auto amounts = rows | std::views::elements<2> | std::ranges::to<std::vector<float>>();
    const auto actual = probe<std::array<float, 2>, csg_cases>("csg_probe", fields.size(), fields, amounts);
    std::ranges::for_each(std::views::indices(fields.size()), [&](std::size_t index) {
        const auto [first_distance, first_width, second_distance, second_width] = fields[index];
        const auto smoothing = amounts[index];
        CAPTURE(first_distance, second_distance, smoothing);
        const auto envelope = [smoothing](float left, float right) {
            return std::ranges::min(std::views::indices(9) | std::views::transform([=](int step) {
                const float t = float(step) / 8;
                return std::lerp(left, right, t) - smoothing * t * (1 - t);
            }));
        };
        const auto results = std::span{actual}.subspan(index * csg_cases.size(), csg_cases.size());
        CHECK(results[shading_csg_case_inverted] == std::array{-first_distance, inf});
        CHECK(results[shading_csg_case_union] == std::array{envelope(first_distance, second_distance), second_width});
        CHECK(results[shading_csg_case_difference] == std::array{-envelope(-first_distance, second_distance), first_width});
        CHECK(results[shading_csg_case_intersection] == std::array{-envelope(-first_distance, -second_distance), first_width});
        CHECK(results[shading_csg_case_morph] == std::array{std::lerp(first_distance, second_distance, smoothing), std::lerp(first_width, second_width, smoothing)});
    });
}

TEST_CASE("A morph from an empty field reaches a finite surface only at the final endpoint", "[gpu][shading][fields]") {
    constexpr std::array field{inf, 0.0F, -1.0F, 2.0F};
    constexpr std::array amounts{0.0F, 0.5F, 1.0F};
    const auto results = probe<std::array<float, 2>, std::array{shading_csg_case_morph}>("csg_probe", amounts.size(), std::array{field, field, field}, amounts);
    std::ranges::for_each(std::views::zip(amounts, results), [](const auto& row) static {
        const auto [amount, result] = row;
        CAPTURE(amount);
        CHECK(result == std::array{amount == 1.0F ? -1.0F : inf, amount * 2.0F});
    });
}

TEST_CASE("At full stack depth every translated disc contributes to the signed distance of the union", "[gpu][shading][fields]") {
    const auto leaves =
        std::views::indices(8) | std::views::transform([](int leaf) { return record(primitive(metal_distance_field_code_ellipse, {1, 1, 2, 0}, {}, {{{2, 0}, {0, 1}, {-3.0F * float(leaf), 0}}})); });
    const auto records = std::views::concat(leaves, std::views::repeat(record(primitive(metal_distance_field_code_union)), 7)) | std::ranges::to<std::vector<Field_record>>();
    const std::array program{metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = 8}};
    const auto points = std::views::iota(-4, 47)
                        | std::views::transform([](int x) static { return std::views::iota(-2, 3) | std::views::transform([x](int y) { return std::array{float(x) / 4, float(y)}; }); })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto actual = probe<std::array<float, 2>>("field_vm_probe", points.size(), records, program, points);
    std::ranges::for_each(std::views::zip(points, actual), [](const auto& entry) static {
        const auto [point, got] = entry;
        const auto nearest = std::clamp(std::round(2 * point[0] / 3), 0.0F, 7.0F);
        const float distance = std::hypot(2 * point[0] - 3 * nearest, point[1]) - 1;
        CAPTURE(point);
        CHECK_THAT(got, Catch::Matchers::RangeEquals(std::array<float, 2>{distance, 2}, test::Tolerance{2e-6}));
    });
}

TEST_CASE("Halftone screens distribute thresholds uniformly over their unit cells", "[gpu][shading][fields]") {
    constexpr std::uint32_t side = 256;
    constexpr std::size_t area = std::size_t{side} * std::size_t{side};
    constexpr std::size_t spots = std::size_t{metal_spot_function_code_cross} + 1U;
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

TEST_CASE("Optical coverage preserves small nonzero optical depths and the branch seam", "[gpu][shading][fields]") {
    const std::array depths{0.0F, 1e-7F, 1e-5F, 0.49F, 0.5F, 0.51F, 10.0F};
    const auto actual = probe<float>("optical_probe", depths.size(), depths);
    std::ranges::for_each(std::views::zip(depths, actual), [](const auto& entry) static {
        const auto [depth, got] = entry;
        CAPTURE(depth);
        const double expected = -std::expm1(-double(depth));
        CHECK_THAT(double(got), WithinAbs(expected, std::max(1e-14, expected * 4e-7)));
    });
}

}
