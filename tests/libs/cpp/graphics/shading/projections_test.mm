#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/distortion.h"
#include "graphics/shading/projections.h"
}

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float nan = std::numeric_limits<float>::quiet_NaN();
constexpr float inf = std::numeric_limits<float>::infinity();
constexpr std::array distortion_cases{shading_distortion_case_distorted, shading_distortion_case_undistorted, shading_distortion_case_round_trip, shading_distortion_case_inverse_round_trip};
constexpr std::array projection_cases{shading_projection_case_traced, shading_projection_case_placed, shading_projection_case_lit};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto brown_conrady = [](metal_lens_distortion_parameters lens, std::array<float, 2> point) static {
    const auto px = double(point[0]);
    const auto py = double(point[1]);
    const double r2 = (px * px) + (py * py);
    const double factor = 1 + (double(lens.k1) * r2) + (double(lens.k2) * r2 * r2) + (double(lens.k3) * r2 * r2 * r2);
    return std::array{
        (px * factor) + (2 * double(lens.p1) * px * py) + (double(lens.p2) * ((3 * px * px) + (py * py))),
        (py * factor) + (double(lens.p1) * ((px * px) + (3 * py * py))) + (2 * double(lens.p2) * px * py)
    };
};

auto expected_direction(const metal_projection_parameters& lens, std::array<float, 2> pixel) -> std::array<double, 4> {
    const auto width = double(lens.width);
    const auto height = double(lens.height);
    const double wx = ((double(pixel[0]) - (0.5 * width)) * double(lens.size.x) / width) + double(lens.center.x);
    const double wy = (((0.5 * height) - double(pixel[1])) * double(lens.size.y) / height) + double(lens.center.y);
    const double cx = (double(pixel[0]) - (0.5 * width)) / width;
    const double cy = ((0.5 * height) - double(pixel[1])) / width;
    const double radius = std::hypot(cx, cy);
    const double az = std::atan2(cy, cx);
    const double circle = std::min(width, height) / width;
    const auto normalized = [](double dx, double dy, double dz) {
        const double inv = 1.0 / std::sqrt((dx * dx) + (dy * dy) + (dz * dz));
        return std::array{dx * inv, dy * inv, dz * inv, 1.0};
    };
    const auto spherical = [](double theta, double azimuth) { return std::array{std::cos(azimuth) * std::sin(theta), std::sin(azimuth) * std::sin(theta), -std::cos(theta), 1.0}; };
    switch (lens.kind) {
    case metal_projection_code_rectilinear:
    case metal_projection_code_fitted:
        return normalized(wx, wy, -1.0);
    case metal_projection_code_orthographic:
        return {0.0, 0.0, -1.0, 1.0};
    case metal_projection_code_equirectangular: {
        const double lon = ((double(pixel[0]) / width) - 0.5) * 2.0 * std::numbers::pi;
        const double lat = (0.5 - (double(pixel[1]) / height)) * std::numbers::pi;
        return {std::sin(lon) * std::cos(lat), std::sin(lat), -std::cos(lon) * std::cos(lat), 1.0};
    }
    case metal_projection_code_cylindrical: {
        const double lat = std::atan(wy);
        return {std::sin(wx) * std::cos(lat), std::sin(lat), -std::cos(wx) * std::cos(lat), 1.0};
    }
    case metal_projection_code_equidistant:
        return spherical(radius * double(lens.sweep) / circle, az);
    case metal_projection_code_equisolid:
        return spherical(2.0 * std::asin(radius / (2.0 * double(lens.focal_ratio))), az);
    case metal_projection_code_stereographic:
        return spherical(2.0 * std::atan(radius * 2.0 * std::tan(double(lens.sweep) / 4.0)), az);
    case metal_projection_code_panini: {
        const auto dist = double(lens.panini.x);
        const auto squeeze = double(lens.panini.y);
        const double scale_x = dist + std::cos(double(lens.sweep) / 2.0);
        const double scale_y = 2.0 * std::sin(double(lens.sweep) / 2.0);
        const double px = cx * scale_y;
        const double py = cy * scale_y;
        const double phi = std::atan2(px, scale_x) + std::asin(px * dist / std::hypot(scale_x, px));
        const double cos_phi = std::cos(phi);
        const double bend = cos_phi + (squeeze * (1.0 - cos_phi));
        const double vertical = (py * (dist + cos_phi) / scale_x) * (squeeze == 0.0 ? 1.0 : cos_phi / bend);
        return normalized(std::sin(phi), vertical, -cos_phi);
    }
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto lens_of = [](metal_projection_code kind, float compression = 0.0F) static {
    return metal_projection_parameters{
        .kind = kind,
        .upright = 0,
        .width = 800,
        .height = 600,
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp,
        .center = {0, 0},
        .size = {2, 1.5F},
        .has_distortion = 0,
        .distortion = {},
        .sweep = 2.0F,
        .focal_ratio = 0.7F,
        .panini = {0.8F, compression},
        .alpha = 0.25F
    };
};

template <typename Lens, std::size_t Lenses, std::size_t Points>
constexpr auto probe_grid(const std::array<Lens, Lenses>& lenses, const std::array<std::array<float, 2>, Points>& points) {
    struct Grid {
        std::array<Lens, Lenses * Points> lenses{};
        std::array<std::array<float, 2>, Lenses * Points> points{};

        constexpr Grid(const std::array<Lens, Lenses>& lens_values, const std::array<std::array<float, 2>, Points>& point_values) {
            const auto samples = std::views::indices(Lenses * Points);
            std::ranges::transform(samples, lenses.begin(), [&lens_values](std::size_t at) { return lens_values[at / Points]; });
            std::ranges::transform(samples, points.begin(), [&point_values](std::size_t at) { return point_values[at % Points]; });
        }
    };

    return Grid{lenses, points};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Brown-Conrady distortion matches the polynomial and both inverse compositions", "[gpu][shading][distortion]") {
    constexpr std::array lenses{
        metal_lens_distortion_parameters{.k1 = -0.15F, .k2 = 0.03F, .p1 = 0, .p2 = 0, .k3 = 0.01F, .fold = 2},
        metal_lens_distortion_parameters{.k1 = 0.2F, .k2 = 0.04F, .p1 = 0, .p2 = 0, .k3 = 0.005F, .fold = inf},
        metal_lens_distortion_parameters{.k1 = 0.05F, .k2 = 0.02F, .p1 = 0.015F, .p2 = -0.025F, .k3 = -0.002F, .fold = 2}
    };
    constexpr std::array points{std::array<float, 2>{0, 0}, std::array<float, 2>{0.4F, -0.3F}, std::array<float, 2>{-0.6F, 0.25F}, std::array<float, 2>{0.2F, 0.7F}};
    const auto [cases, pixels] = probe_grid(lenses, points);
    const auto actual = probe<std::array<float, 4>, distortion_cases>("distortion_probe", cases.size(), cases, pixels);
    std::ranges::for_each(actual.zip(cases, pixels), [](const auto& observation) static {
        const auto& [lens, point, warped, restored, round_trip, inverse_round_trip] = observation;
        CAPTURE(lens.k1, lens.k2, lens.p1, lens.p2, lens.k3, point);
        REQUIRE(std::ranges::all_of(std::array{warped[2], restored[2], round_trip[2], inverse_round_trip[2]}, [](double present) static { return WithinAbs(1, 0).match(present); }));
        CHECK_THAT(std::span{warped}.first(point.size()), Catch::Matchers::RangeEquals(brown_conrady(lens, point), test::Tolerance{2e-6}));
        CHECK_THAT(std::span{round_trip}.first(point.size()), Catch::Matchers::RangeEquals(point, test::Tolerance{2e-6}));
        CHECK_THAT(std::span{inverse_round_trip}.first(point.size()), Catch::Matchers::RangeEquals(point, test::Tolerance{2e-6}));
    });
}

TEST_CASE_METHOD(shading::Probes, "Distortion refuses points beyond a radial fold and a singular tangential inverse with no real solution", "[gpu][shading][distortion]") {
    const std::array lenses{
        metal_lens_distortion_parameters{.k1 = -1.0F, .k2 = 0, .p1 = 0, .p2 = 0, .k3 = 0, .fold = 1.0F / 3.0F},
        metal_lens_distortion_parameters{.k1 = 0, .k2 = 0, .p1 = 0, .p2 = -1.0F / 6.0F, .k3 = 0, .fold = inf}
    };
    const std::array points{std::array<float, 2>{0.9F, 0}, std::array<float, 2>{1, 0}};
    const auto result = probe<std::array<float, 4>, distortion_cases>("distortion_probe", lenses.size(), lenses, points);
    const auto distorted = result.values<shading_distortion_case_distorted>();
    const auto undistorted = result.values<shading_distortion_case_undistorted>();
    CHECK_THAT(distorted[0][2], WithinAbs(0, 0));
    CHECK_THAT(undistorted[0][2], WithinAbs(0, 0));
    CHECK_THAT(distorted[1][2], WithinAbs(1, 0));
    CHECK_THAT(distorted[1][0], WithinAbs(0.5, 1e-6));
    CHECK_THAT(undistorted[1][2], WithinAbs(0, 0));
}

TEST_CASE_METHOD(shading::Probes, "All nine camera projections match independent double-precision ray directions and recover pixels and depths", "[gpu][shading][projection]") {
    constexpr std::array lenses{
        lens_of(metal_projection_code_rectilinear),
        lens_of(metal_projection_code_fitted),
        lens_of(metal_projection_code_orthographic),
        lens_of(metal_projection_code_equirectangular),
        lens_of(metal_projection_code_cylindrical),
        lens_of(metal_projection_code_equidistant),
        lens_of(metal_projection_code_equisolid),
        lens_of(metal_projection_code_stereographic),
        lens_of(metal_projection_code_panini),
        lens_of(metal_projection_code_panini, 0.4F)
    };
    constexpr std::array pixels{std::array<float, 2>{400, 300}, std::array<float, 2>{512.5F, 225.5F}, std::array<float, 2>{270.5F, 390.5F}};
    const auto [cases, points] = probe_grid(lenses, pixels);
    const auto actual = probe<std::array<float, 4>, projection_cases>("projection_probe", cases.size(), cases, points);
    std::ranges::for_each(actual.zip(cases, points), [](const auto& observation) static {
        const auto& [lens, pixel, heading, projected, lit] = observation;
        const auto want_dir = expected_direction(lens, pixel);
        CAPTURE(lens.kind, lens.panini.y, pixel);
        REQUIRE_THAT(heading[3], WithinAbs(1, 0));
        REQUIRE_THAT(projected[3], WithinAbs(1, 0));
        REQUIRE_THAT(lit[1], WithinAbs(1, 0));
        CHECK_THAT(heading, Catch::Matchers::RangeEquals(want_dir, test::Tolerance{2e-6}));
        CHECK_THAT(std::span{projected}.first(pixel.size()), Catch::Matchers::RangeEquals(pixel, test::Tolerance{2e-4}));
        CHECK_THAT(projected[2], WithinAbs(2.5, 1e-6));
        CHECK_THAT(lit[0], WithinAbs(std::pow(want_dir[2], 4), 2e-6));
    });
}

TEST_CASE_METHOD(shading::Probes, "Projections refuse zero, behind-camera, out-of-sweep, and nonfinite inputs", "[gpu][shading][projection]") {
    const std::array lens{lens_of(metal_projection_code_rectilinear)};
    const std::array views{
        std::array<float, 4>{1, 2, -3, 0}, std::array<float, 4>{1, 2, 3, 0}, std::array<float, 4>{0, 0, 0, 0}, std::array<float, 4>{nan, 0, -1, 0}, std::array<float, 4>{1, inf, -1, 0}
    };
    const auto result = probe<std::array<float, 4>>("projected_probe", views.size(), lens, views);
    REQUIRE_THAT(result[0][3], WithinAbs(1, 0));
    CHECK_THAT(result[0], Catch::Matchers::RangeEquals(std::array<float, 4>{400 + (400 / 3.0F), 300 - (800 / 3.0F), 3, 1}, test::Tolerance{2e-4}));
    std::ranges::for_each(std::views::iota(1UZ, views.size()), [&](const auto index) {
        CAPTURE(views[index]);
        CHECK_THAT(result[index][3], WithinAbs(0, 0));
    });
    const std::array invalid_lenses{
        lens_of(metal_projection_code_rectilinear), lens_of(metal_projection_code_rectilinear), lens_of(metal_projection_code_equidistant), lens_of(metal_projection_code_equisolid)
    };
    const std::array points{std::array<float, 2>{nan, 300}, std::array<float, 2>{400, inf}, std::array<float, 2>{799, 300}, std::array<float, 2>{1000, 300}};
    const auto rays = probe<std::array<float, 4>, projection_cases>("projection_probe", points.size(), invalid_lenses, points);
    std::ranges::for_each(rays.zip(invalid_lenses, points), [](const auto& observation) static {
        const auto& [invalid, point, traced, placed, lit] = observation;
        CAPTURE(invalid.kind, point);
        CHECK_THAT(traced[3], WithinAbs(0, 0));
        CHECK_THAT(placed[3], WithinAbs(0, 0));
        CHECK_THAT(lit[1], WithinAbs(0, 0));
    });
}

TEST_CASE_METHOD(shading::Probes, "A third of a turn about the body diagonal cycles all three coordinates", "[gpu][shading][projection]") {
    constexpr std::array<std::array<float, 4>, 1> turn{{{0.5F, 0.5F, 0.5F, 0.5F}}};
    constexpr std::array axis{-3.5F, 0.0F, 0.25F, 7.0F};
    constexpr auto plane = axis.size() * axis.size();
    const auto points = std::views::indices(axis.size() * plane)
                        | std::views::transform([&axis](std::size_t index) { return std::array{axis[index / plane], axis[index / axis.size() % axis.size()], axis[index % axis.size()], 0.0F}; })
                        | std::ranges::to<std::vector>();
    const auto output = probe<std::array<float, 4>>("rotate_probe", points.size(), turn, points);
    std::ranges::for_each(std::views::zip(points, output), [](const auto& entry) static {
        const auto [point, actual] = entry;
        const auto [x, y, z, _] = point;
        CAPTURE(point);
        CHECK(actual == std::array{z, x, y, 0.0F});
    });
}

}
