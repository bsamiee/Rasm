#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <bit>
#include <cmath>

#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/camera.h"
}

namespace {

using Catch::Matchers::RangeEquals;
using test::Tolerance;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto brown_conrady(const shading_camera_distortion& lens, double x, double y) -> std::array<double, 2> {
    const double r2 = x * x + y * y;
    const double radial = 1 + double(lens.k1) * r2 + double(lens.k2) * r2 * r2 + double(lens.k3) * std::pow(r2, 3) + double(lens.k4) * std::pow(r2, 4);
    return {x * radial + 2 * double(lens.p1) * x * y + double(lens.p2) * (r2 + 2 * x * x), y * radial + double(lens.p1) * (r2 + 2 * y * y) + 2 * double(lens.p2) * x * y};
}

auto lens_of(shading_camera_projection kind, float factor = 0, float distance = 0, float squeeze = 0) -> shading_camera_lens {
    return {.kind = kind, .width = 800, .height = 600, .center = {0.125F, -0.0625F}, .size = {1.6F, 1.2F}, .factor = factor, .sweep = 2, .panini = {distance, squeeze}, .distortion = {}};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lens bends its image plane by the polynomial of Brown and Conrady, and the inverse finds the point again", "[shading][camera]") {
    const auto lens = GENERATE(shading_camera_distortion{.k1 = -0.15F, .k2 = 0.03F, .p1 = 0, .p2 = 0, .k3 = 0.01F, .k4 = 0, .fold = 2},
        shading_camera_distortion{.k1 = 0.2F, .k2 = 0.04F, .p1 = 0, .p2 = 0, .k3 = 0.005F, .k4 = 0.001F, .fold = 0},
        shading_camera_distortion{.k1 = 0.05F, .k2 = 0.02F, .p1 = 0.015F, .p2 = -0.025F, .k3 = -0.002F, .k4 = 0, .fold = 2});
    const auto [x, y] = GENERATE(std::array{0.4F, -0.3F}, std::array{-0.6F, 0.25F}, std::array{0.2F, 0.7F});
    CAPTURE(lens.k1, lens.p1, x, y);
    const auto bent = shading_camera_distorted(lens, packed_float2{x, y});
    CHECK_THAT(std::bit_cast<std::array<float, 2>>(bent), RangeEquals(brown_conrady(lens, double(x), double(y)), Tolerance{2e-6}));
    CHECK_THAT(std::bit_cast<std::array<float, 2>>(shading_camera_undistorted(lens, bent)), RangeEquals(std::array{x, y}, Tolerance{2e-6}));
}

TEST_CASE("A point past the fold of a lens lands nowhere, and one no point lands on has no source", "[shading][camera]") {
    constexpr shading_camera_distortion folding{.k1 = -1, .k2 = 0, .p1 = 0, .p2 = 0, .k3 = 0, .k4 = 0, .fold = 1.0F / 3.0F};
    constexpr shading_camera_distortion aslant{.k1 = 0, .k2 = 0, .p1 = 0, .p2 = -1.0F / 6.0F, .k3 = 0, .k4 = 0, .fold = 0};
    CHECK(std::isnan(shading_camera_distorted(folding, packed_float2{0.9F, 0}).x));
    CHECK(std::isnan(shading_camera_undistorted(folding, packed_float2{0.9F, 0}).x));
    CHECK(std::isnan(shading_camera_undistorted(aslant, packed_float2{1, 0}).x));
}

TEST_CASE("Each projection sees a point of its image plane in the direction its definition gives, and shows it there again", "[shading][camera]") {
    struct Seen {
        shading_camera_lens lens;
        std::array<double, 3> direction;
    };

    const auto [lens, direction] = GENERATE(Seen{lens_of(shading_camera_projection_rectilinear), {0.436436, 0.218218, -0.872872}},
        Seen{lens_of(shading_camera_projection_orthographic), {0, 0, -1}},
        Seen{lens_of(shading_camera_projection_fisheye, 0.5F), {0.463768, 0.231884, -0.855072}},
        Seen{lens_of(shading_camera_projection_fisheye, 1e-5F), {0.474362, 0.237181, -0.847777}},
        Seen{lens_of(shading_camera_projection_fisheye), {0.474362, 0.237181, -0.847777}},
        Seen{lens_of(shading_camera_projection_fisheye, -0.5F), {0.480072, 0.240036, -0.84375}},
        Seen{lens_of(shading_camera_projection_fisheye, -1), {0.5, 0.25, -0.829156}},
        Seen{lens_of(shading_camera_projection_equirectangular), {0.464521, 0.247404, -0.850301}},
        Seen{lens_of(shading_camera_projection_cylindrical), {0.465111, 0.242536, -0.851380}},
        Seen{lens_of(shading_camera_projection_panini, 0, 1), {0.458079, 0.229039, -0.858898}},
        Seen{lens_of(shading_camera_projection_panini, 0, 0.8F, 0.4F), {0.456605, 0.216903, -0.862824}});
    CAPTURE(lens.kind, lens.factor, lens.panini.x);
    const auto heading = shading_camera_direction(lens, packed_float2{587.5F, 143.75F});
    CHECK_THAT(std::bit_cast<std::array<float, 3>>(heading), RangeEquals(direction, Tolerance{2e-6}));
    const bool parallel = lens.kind == shading_camera_projection_orthographic;
    const auto shown =
        shading_camera_image_point(lens, parallel ? packed_float3{.x = 0.5F, .y = 0.25F, .z = -2.5F} : packed_float3{.x = 2.5F * heading.x, .y = 2.5F * heading.y, .z = 2.5F * heading.z});
    CHECK_THAT(std::bit_cast<std::array<float, 2>>(shown), RangeEquals(std::array{587.5, 143.75}, Tolerance{2e-4}));
}

TEST_CASE("A lens shows nothing from behind it or past its sweep", "[shading][camera]") {
    const auto flat = lens_of(shading_camera_projection_rectilinear);
    CHECK(std::isnan(shading_camera_image_point(flat, {.x = 1, .y = 2, .z = 3}).x));
    CHECK(std::isnan(shading_camera_image_point(flat, {.x = 0, .y = 0, .z = 0}).x));
    const auto round = lens_of(shading_camera_projection_fisheye);
    CHECK(std::isnan(shading_camera_direction(round, packed_float2{900, 300}).x));
    CHECK(std::isnan(shading_camera_image_point(round, {.x = std::sin(1.1F), .y = 0, .z = -std::cos(1.1F)}).x));
}

}
