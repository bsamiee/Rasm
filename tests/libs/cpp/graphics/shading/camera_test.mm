#include <algorithm>
#include <array>
#include <cmath>
#include <ranges>
#include <span>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include "graphics/shading/camera.h"
#include "testing/tolerance.hxx"

#include "dispatch.hxx"

namespace {

using Catch::Matchers::WithinAbs;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto brown_conrady = [](shading_camera_distortion lens, std::array<float, 2> point) static {
    const auto px = double(point[0]);
    const auto py = double(point[1]);
    const double r2 = (px * px) + (py * py);
    const double factor = 1 + (double(lens.k1) * r2) + (double(lens.k2) * r2 * r2) + (double(lens.k3) * r2 * r2 * r2) + (double(lens.k4) * r2 * r2 * r2 * r2);
    return std::array{
        (px * factor) + (2 * double(lens.p1) * px * py) + (double(lens.p2) * ((3 * px * px) + (py * py))),
        (py * factor) + (double(lens.p1) * ((px * px) + (3 * py * py))) + (2 * double(lens.p2) * px * py)
    };
};

auto expected_direction(const shading_camera_lens& lens, std::array<float, 2> pixel) -> std::array<double, 4> {
    const auto width = double(lens.width);
    const auto height = double(lens.height);
    const double wx = ((double(pixel[0]) - (0.5 * width)) * double(lens.size.x) / width) + double(lens.center.x);
    const double wy = (((0.5 * height) - double(pixel[1])) * double(lens.size.y) / height) + double(lens.center.y);
    const double radius = std::hypot(wx, wy);
    const double azimuth = std::atan2(wy, wx);
    const auto factor = double(lens.factor);
    const auto normalized = [](double dx, double dy, double dz) {
        const double inv = 1.0 / std::sqrt((dx * dx) + (dy * dy) + (dz * dz));
        return std::array{dx * inv, dy * inv, dz * inv, 1.0};
    };
    switch (lens.kind) {
    case shading_camera_projection_rectilinear:
        return normalized(wx, wy, -1.0);
    case shading_camera_projection_orthographic:
        return {0.0, 0.0, -1.0, 1.0};
    case shading_camera_projection_fisheye: {
        const double angle = factor > 0 ? std::atan(factor * radius) / factor : factor < 0 ? std::asin(factor * radius) / factor : radius;
        return {std::cos(azimuth) * std::sin(angle), std::sin(azimuth) * std::sin(angle), -std::cos(angle), 1.0};
    }
    case shading_camera_projection_equirectangular:
        return {std::sin(wx) * std::cos(wy), std::sin(wy), -std::cos(wx) * std::cos(wy), 1.0};
    case shading_camera_projection_cylindrical: {
        const double lat = std::atan(wy);
        return {std::sin(wx) * std::cos(lat), std::sin(lat), -std::cos(wx) * std::cos(lat), 1.0};
    }
    case shading_camera_projection_panini: {
        const auto dist = double(lens.panini.x);
        const auto squeeze = double(lens.panini.y);
        const double phi = std::atan2(wx, 1.0 + dist) + std::asin(wx * dist / std::hypot(1.0 + dist, wx));
        const double cos_phi = std::cos(phi);
        const double bend = cos_phi + (squeeze * (1.0 - cos_phi));
        const double vertical = (wy * (dist + cos_phi) / (1.0 + dist)) * (squeeze == 0.0 ? 1.0 : cos_phi / bend);
        return normalized(std::sin(phi), vertical, -cos_phi);
    }
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto lens_of = [](shading_camera_projection kind, float factor = 0.0F, float compression = 0.0F) static {
    return shading_camera_lens{
        .kind = kind, .width = 800, .height = 600, .center = {0.125F, -0.0625F}, .size = {1.6F, 1.2F}, .factor = factor, .sweep = 2.0F, .panini = {0.8F, compression}, .distortion = {}
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "Brown-Conrady distortion matches the polynomial and both inverse compositions", "[gpu][shading][distortion]") {
    constexpr std::array lenses{
        shading_camera_distortion{.k1 = -0.15F, .k2 = 0.03F, .p1 = 0, .p2 = 0, .k3 = 0.01F, .k4 = 0, .fold = 2},
        shading_camera_distortion{.k1 = 0.2F, .k2 = 0.04F, .p1 = 0, .p2 = 0, .k3 = 0.005F, .k4 = 0.001F, .fold = 0},
        shading_camera_distortion{.k1 = 0.05F, .k2 = 0.02F, .p1 = 0.015F, .p2 = -0.025F, .k3 = -0.002F, .k4 = 0, .fold = 2}
    };
    constexpr std::array points{std::array<float, 2>{0, 0}, std::array<float, 2>{0.4F, -0.3F}, std::array<float, 2>{-0.6F, 0.25F}, std::array<float, 2>{0.2F, 0.7F}};
    const auto [cases, places] = graphics::shading::pairs(lenses, points);
    const auto actual = probe<std::array<std::array<float, 4>, 4>>("distortion_probe", cases, places);
    std::ranges::for_each(std::views::zip(cases, places, actual), [](const auto& observation) static {
        const auto& [lens, point, mapped] = observation;
        const auto& [warped, restored, round_trip, inverse_round_trip] = mapped;
        CAPTURE(lens.k1, lens.k2, lens.p1, lens.p2, lens.k3, point);
        REQUIRE(std::ranges::all_of(mapped, [](const auto& result) static { return WithinAbs(1, 0).match(double{result[2]}); }));
        CHECK_THAT(std::span{warped}.first(point.size()), Catch::Matchers::RangeEquals(brown_conrady(lens, point), test::Tolerance{2e-6}));
        CHECK_THAT(std::span{round_trip}.first(point.size()), Catch::Matchers::RangeEquals(point, test::Tolerance{2e-6}));
        CHECK_THAT(std::span{inverse_round_trip}.first(point.size()), Catch::Matchers::RangeEquals(point, test::Tolerance{2e-6}));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "Distortion refuses points beyond a radial fold and a singular tangential inverse with no real solution", "[gpu][shading][distortion]") {
    const std::array lenses{
        shading_camera_distortion{.k1 = -1.0F, .k2 = 0, .p1 = 0, .p2 = 0, .k3 = 0, .k4 = 0, .fold = 1.0F / 3.0F},
        shading_camera_distortion{.k1 = 0, .k2 = 0, .p1 = 0, .p2 = -1.0F / 6.0F, .k3 = 0, .k4 = 0, .fold = 0}
    };
    const std::array points{std::array<float, 2>{0.9F, 0}, std::array<float, 2>{1, 0}};
    const auto result = probe<std::array<std::array<float, 4>, 4>>("distortion_probe", lenses, points);
    const auto& [folded, inverse_folded, _, _] = result[0];
    const auto& [singular, inverse_singular, _, _] = result[1];
    CHECK_THAT(folded[2], WithinAbs(0, 0));
    CHECK_THAT(inverse_folded[2], WithinAbs(0, 0));
    CHECK_THAT(singular[2], WithinAbs(1, 0));
    CHECK_THAT(singular[0], WithinAbs(0.5, 1e-6));
    CHECK_THAT(inverse_singular[2], WithinAbs(0, 0));
}

TEST_CASE_METHOD(graphics::shading::Probes, "Every camera projection matches independent double-precision ray directions and recovers pixels and depths", "[gpu][shading][projection]") {
    auto lenses = magic_enum::enum_values<shading_camera_projection>() | std::views::transform([](shading_camera_projection kind) static { return lens_of(kind); }) | std::ranges::to<std::vector>();
    lenses.append_range(std::array{lens_of(shading_camera_projection_fisheye, 0.5F), lens_of(shading_camera_projection_fisheye, -0.5F), lens_of(shading_camera_projection_panini, 0.0F, 0.4F)});
    constexpr std::array pixels{std::array<float, 2>{400, 300}, std::array<float, 2>{512.5F, 225.5F}, std::array<float, 2>{270.5F, 390.5F}};
    const auto [cases, points] = graphics::shading::pairs(lenses, pixels);
    const auto actual = probe<std::array<std::array<float, 4>, 2>>("projection_probe", cases, points);
    std::ranges::for_each(std::views::zip(cases, points, actual), [](const auto& observation) static {
        const auto& [lens, pixel, result] = observation;
        const auto& [heading, projected] = result;
        const auto want_dir = expected_direction(lens, pixel);
        CAPTURE(lens.kind, lens.factor, lens.panini.y, pixel);
        REQUIRE_THAT(heading[3], WithinAbs(1, 0));
        REQUIRE_THAT(projected[3], WithinAbs(1, 0));
        CHECK_THAT(heading, Catch::Matchers::RangeEquals(want_dir, test::Tolerance{2e-6}));
        CHECK_THAT(std::span{projected}.first(pixel.size()), Catch::Matchers::RangeEquals(pixel, test::Tolerance{2e-4}));
        CHECK_THAT(projected[2], WithinAbs(2.5, 1e-6));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "Projections refuse points behind the camera and pixels past the sweep of the lens", "[gpu][shading][projection]") {
    constexpr std::array lens{lens_of(shading_camera_projection_rectilinear)};
    constexpr std::array views{std::array<float, 4>{1, 2, -3, 0}, std::array<float, 4>{1, 2, 3, 0}, std::array<float, 4>{0, 0, 0, 0}};
    const auto result = probe<std::array<float, 4>>("projected_probe", views, lens);
    CHECK_THAT(result[0], Catch::Matchers::RangeEquals(std::array<float, 4>{400 + (500 * ((1 / 3.0F) - 0.125F)), 300 - (500 * ((2 / 3.0F) + 0.0625F)), 3, 1}, test::Tolerance{2e-4}));
    CHECK_THAT((std::array{result[1][3], result[2][3]}), Catch::Matchers::RangeEquals(std::array{0.0F, 0.0F}));
    constexpr std::array lenses{lens_of(shading_camera_projection_fisheye), lens_of(shading_camera_projection_fisheye, -0.5F)};
    constexpr std::array points{std::array<float, 2>{900, 300}, std::array<float, 2>{1000, 300}};
    const auto rays = probe<std::array<std::array<float, 4>, 2>>("projection_probe", lenses, points);
    std::ranges::for_each(std::views::zip(lenses, rays), [](const auto& observation) static {
        const auto& [past, ray] = observation;
        const auto& [traced, placed] = ray;
        CAPTURE(past.factor);
        CHECK_THAT((std::array{traced[3], placed[3]}), Catch::Matchers::RangeEquals(std::array{0.0F, 0.0F}));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A third of a turn about the body diagonal cycles all three coordinates", "[gpu][shading][projection]") {
    constexpr std::array<std::array<float, 4>, 1> turn{{{0.5F, 0.5F, 0.5F, 0.5F}}};
    constexpr std::array axis{-3.5F, 0.0F, 0.25F, 7.0F};
    const auto points = graphics::shading::crossed([](float x, float y, float z) static { return std::array{x, y, z, 0.0F}; }, axis, axis, axis);
    const auto output = probe<std::array<float, 4>>("rotate_probe", points, turn);
    std::ranges::for_each(std::views::zip(points, output), [](const auto& entry) static {
        const auto [point, actual] = entry;
        const auto [x, y, z, _] = point;
        CAPTURE(point);
        CHECK(actual == std::array{z, x, y, 0.0F});
    });
}

}
