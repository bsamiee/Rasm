#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <complex>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "metal/compute_harness.hpp"
#include "shading_math_probes.metal"

namespace {

using namespace rasm::test::metal;
using Catch::Matchers::WithinAbs;
using rasm::test::ApproxVec;
using rasm::test::ExpectedValue;

// --- [TYPES] ---------------------------------------------------------------------------

using Point = std::array<float, 2>;
using Color = std::array<float, 4>;
using Words = std::array<std::uint32_t, 4>;
using Curve = std::array<Point, 4>;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double pi = std::numbers::pi_v<double>;
constexpr float nan = std::numeric_limits<float>::quiet_NaN();
constexpr float inf = std::numeric_limits<float>::infinity();
constexpr int samples = 10000;

// --- [MODELS] --------------------------------------------------------------------------

struct Field_record {
    rasm_metal_step_header header;
    rasm_metal_field_instruction_parameters instruction;
    std::uint32_t reserved;
};

static_assert(sizeof(Field_record) == 80 && offsetof(Field_record, instruction) == 16 && offsetof(Field_record, reserved) == 76);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GPU]

template <typename T>
auto require_value(std::expected<T, Compute_error> result) -> T {
    INFO(result.error_or(Compute_error{}).detail);
    REQUIRE(result.has_value());
    return *std::move(result);
}

auto check_scalar(float actual, float expected, double tolerance) -> void {
    if (std::isinf(expected)) {
        CHECK(std::isinf(actual));
        CHECK(std::signbit(actual) == std::signbit(expected));
        return;
    }
    REQUIRE(std::isfinite(actual));
    CHECK_THAT(double(actual), WithinAbs(double(expected), tolerance));
}

template <typename Output>
auto run_probe(std::string_view entry, std::size_t count, std::size_t elements, std::span<const Texture_binding> textures, const Compute_harness& harness, const auto&... inputs)
    -> std::vector<Output> {
    const auto sources = std::array{require_value(harness.buffer(std::as_bytes(std::span{inputs})))...};
    const std::vector<std::byte> sentinel(count * elements * sizeof(Output), std::byte{0xFF});
    const auto output = require_value(harness.buffer(sentinel));
    std::array<Buffer_binding, sizeof...(inputs) + 1> bindings{};
    bindings[0] = {.index = 0, .buffer = output};
    for (const auto index : std::views::iota(0UZ, sources.size())) {
        bindings[index + 1] = {.index = index + 1, .buffer = sources[index]};
    }
    const auto dispatched = harness.dispatch(entry, MTLSizeMake(count, 1, 1), bindings, std::nullopt, textures);
    INFO(dispatched.error_or(Compute_error{}).detail);
    REQUIRE_THAT(dispatched, ExpectedValue());
    return require_value(harness.read<Output>(output));
}

template <typename Output>
auto probe(std::string_view entry, std::size_t count, std::size_t elements, const auto&... inputs) -> std::vector<Output> {
    @autoreleasepool {
        const auto harness = require_value(Compute_harness::open(RASM_TEST_METALLIB));
        return run_probe<Output>(entry, count, elements, {}, harness, inputs...);
    }
}

template <typename Output>
auto texture_probe(std::string_view entry, std::size_t count, std::size_t elements, MTLSize extent, std::span<const Color> texels, const auto&... inputs) -> std::vector<Output> {
    REQUIRE(texels.size() == extent.width * extent.height);
    @autoreleasepool {
        const auto harness = require_value(Compute_harness::open(RASM_TEST_METALLIB));
        const auto image = require_value(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(texels)));
        const std::array textures{Texture_binding{.index = 0, .texture = image}};
        return run_probe<Output>(entry, count, elements, textures, harness, inputs...);
    }
}

// --- [BEZIER]

constexpr auto complex_point = [](Point p) static { return std::complex<double>{double(p[0]), double(p[1])}; };

constexpr auto bezier_at = [](const Curve& curve, double t) static {
    const double s = 1.0 - t;
    return s * s * complex_point(curve[0]) + 2.0 * s * t * complex_point(curve[1]) + t * t * complex_point(curve[2]);
};

constexpr auto line_winding = [](std::complex<double> a, std::complex<double> b) static {
    const bool above = a.imag() > 0;
    const bool next_above = b.imag() > 0;
    return above != next_above && (a.real() * b.imag() - b.real() * a.imag()) / (b.imag() - a.imag()) > 0 ? (above ? 1 : -1) : 0;
};

constexpr auto winding_reference = [](const Curve& curve) static {
    const auto p = complex_point(curve[3]);
    return std::ranges::fold_left(std::views::iota(0, samples)
                                      | std::views::transform([&](int i) { return line_winding(bezier_at(curve, double(i) / samples) - p, bezier_at(curve, double(i + 1) / samples) - p); }),
                                  0,
                                  std::plus{});
};

constexpr auto distance_reference = [](const Curve& curve) static {
    const auto target = complex_point(curve[3]);
    const auto dist_sq = [&](double t) { return std::norm(bezier_at(curve, t) - target); };
    const auto best = std::ranges::min(std::views::iota(0, samples + 1), {}, [&](int i) { return dist_sq(double(i) / samples); });
    const double lo = std::max(0.0, double(best - 1) / samples);
    const double hi = std::min(1.0, double(best + 1) / samples);
    constexpr double inv_phi = 0.6180339887498948482;
    const auto [a, b] = std::ranges::fold_left(std::views::iota(0, 48), std::pair{lo, hi}, [&](auto interval, int) {
        const auto [left, right] = interval;
        const double span = right - left;
        const double x1 = right - inv_phi * span;
        const double x2 = left + inv_phi * span;
        return dist_sq(x1) < dist_sq(x2) ? std::pair{left, x2} : std::pair{x1, right};
    });
    return std::min({dist_sq(lo), dist_sq(hi), dist_sq(std::midpoint(a, b))});
};

// --- [FIELDS]

constexpr auto primitive = [](rasm_metal_distance_field_code code, Color first = {}, Color second = {}, std::array<Point, 3> frame = {{{1, 0}, {0, 1}, {0, 0}}}) static {
    return rasm_metal_field_instruction_parameters{
        .code = code, .frame = std::bit_cast<rasm_metal_packed_float3x2>(frame), .first = std::bit_cast<packed_float4>(first), .second = std::bit_cast<packed_float4>(second)};
};

constexpr auto record = [](rasm_metal_field_instruction_parameters instruction) static {
    return Field_record{.header = {.stride = sizeof(Field_record), .reserved = {}}, .instruction = instruction, .reserved = 0};
};

// --- [PROJECTIONS]

constexpr auto lens_of = [](rasm_metal_projection_code kind, float compression = 0.0F) static {
    return rasm_metal_projection_parameters{.kind = kind,
                                            .upright = 0,
                                            .width = 800,
                                            .height = 600,
                                            .across = rasm_metal_wrap_mode_code_clamp,
                                            .down = rasm_metal_wrap_mode_code_clamp,
                                            .center = {0, 0},
                                            .size = {2, 1.5F},
                                            .has_distortion = 0,
                                            .distortion = {},
                                            .sweep = 2.0F,
                                            .focal_ratio = 0.7F,
                                            .panini = {0.8F, compression},
                                            .alpha = 0.25F};
};

auto expected_direction(const rasm_metal_projection_parameters& lens, Point pixel) -> std::array<double, 4> {
    const double w = double(lens.width);
    const double h = double(lens.height);
    const double wx = (double(pixel[0]) - 0.5 * w) * double(lens.size.x) / w + double(lens.center.x);
    const double wy = (0.5 * h - double(pixel[1])) * double(lens.size.y) / h + double(lens.center.y);
    const double cx = (double(pixel[0]) - 0.5 * w) / w;
    const double cy = (0.5 * h - double(pixel[1])) / w;
    const double r = std::hypot(cx, cy);
    const double az = std::atan2(cy, cx);
    const double circle = std::min(w, h) / w;
    const auto normalized = [](double x, double y, double z) {
        const double inv = 1.0 / std::sqrt(x * x + y * y + z * z);
        return std::array{x * inv, y * inv, z * inv, 1.0};
    };
    const auto spherical = [](double theta, double azimuth) { return std::array{std::cos(azimuth) * std::sin(theta), std::sin(azimuth) * std::sin(theta), -std::cos(theta), 1.0}; };
    switch (lens.kind) {
    case rasm_metal_projection_code_rectilinear:
    case rasm_metal_projection_code_fitted:
        return normalized(wx, wy, -1.0);
    case rasm_metal_projection_code_orthographic:
        return {0.0, 0.0, -1.0, 1.0};
    case rasm_metal_projection_code_equirectangular: {
        const double lon = (double(pixel[0]) / w - 0.5) * 2.0 * pi;
        const double lat = (0.5 - double(pixel[1]) / h) * pi;
        return {std::sin(lon) * std::cos(lat), std::sin(lat), -std::cos(lon) * std::cos(lat), 1.0};
    }
    case rasm_metal_projection_code_cylindrical: {
        const double lat = std::atan(wy);
        return {std::sin(wx) * std::cos(lat), std::sin(lat), -std::cos(wx) * std::cos(lat), 1.0};
    }
    case rasm_metal_projection_code_equidistant:
        return spherical(r * double(lens.sweep) / circle, az);
    case rasm_metal_projection_code_equisolid:
        return spherical(2.0 * std::asin(r / (2.0 * double(lens.focal_ratio))), az);
    case rasm_metal_projection_code_stereographic:
        return spherical(2.0 * std::atan(r * 2.0 * std::tan(double(lens.sweep) / 4.0)), az);
    case rasm_metal_projection_code_panini: {
        const double d = double(lens.panini.x);
        const double s = double(lens.panini.y);
        const double scale_x = d + std::cos(double(lens.sweep) / 2.0);
        const double scale_y = 2.0 * std::sin(double(lens.sweep) / 2.0);
        const double px = cx * scale_y;
        const double py = cy * scale_y;
        const double phi = std::atan2(px, scale_x) + std::asin(px * d / std::hypot(scale_x, px));
        const double c = std::cos(phi);
        const double bend = c + s * (1.0 - c);
        const double v = (py * (d + c) / scale_x) * (s == 0.0 ? 1.0 : c / bend);
        return normalized(std::sin(phi), v, -c);
    }
    }
}

constexpr auto brown_conrady = [](rasm_metal_lens_distortion_parameters lens, Point point) static {
    const double x = double(point[0]);
    const double y = double(point[1]);
    const double r2 = x * x + y * y;
    const double factor = 1 + double(lens.k1) * r2 + double(lens.k2) * r2 * r2 + double(lens.k3) * r2 * r2 * r2;
    return std::array{x * factor + 2 * double(lens.p1) * x * y + double(lens.p2) * (3 * x * x + y * y), y * factor + double(lens.p1) * (x * x + 3 * y * y) + 2 * double(lens.p2) * x * y};
};

// --- [SAMPLING]

constexpr auto sample_at = [](Point point, rasm_metal_wrap_mode_code wrap, rasm_metal_sampling_code sampling, int reach) static {
    return shading_sample_input{.point = std::bit_cast<packed_float2>(point), .sampling = sampling, .wrap = wrap, .reach = reach};
};

constexpr std::array wraps{rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_periodic, rasm_metal_wrap_mode_code_mirror};
constexpr std::array kernels{rasm_metal_sampling_code_nearest, rasm_metal_sampling_code_linear, rasm_metal_sampling_code_cubic, rasm_metal_sampling_code_lanczos};

auto filter_weight(rasm_metal_sampling_code sampling, int reach, double delta) -> double {
    const double d = std::abs(delta);
    switch (sampling) {
    case rasm_metal_sampling_code_nearest:
        return d < 0.5 ? 1.0 : 0.0;
    case rasm_metal_sampling_code_linear:
        return std::max(1.0 - d, 0.0);
    case rasm_metal_sampling_code_cubic: {
        constexpr double a = -0.75;
        return d < 1.0 ? (a + 2.0) * d * d * d - (a + 3.0) * d * d + 1.0 : d < 2.0 ? a * d * d * d - 5.0 * a * d * d + 8.0 * a * d - 4.0 * a : 0.0;
    }
    case rasm_metal_sampling_code_lanczos:
        return d == 0.0 ? 1.0 : d < double(reach) ? double(reach) * std::sin(pi * d) * std::sin(pi * d / double(reach)) / (pi * pi * d * d) : 0.0;
    }
}

auto wrap_index(rasm_metal_wrap_mode_code wrap, int index, int size) -> std::optional<int> {
    switch (wrap) {
    case rasm_metal_wrap_mode_code_black:
        return index >= 0 && index < size ? std::optional{index} : std::nullopt;
    case rasm_metal_wrap_mode_code_clamp:
        return std::clamp(index, 0, size - 1);
    case rasm_metal_wrap_mode_code_periodic: {
        const int r = index % size;
        return r < 0 ? r + size : r;
    }
    case rasm_metal_wrap_mode_code_mirror: {
        const int period = 2 * size;
        const int r = ((index % period) + period) % period;
        return r < size ? r : period - 1 - r;
    }
    }
}

auto convolve_reference(std::span<const Color> image, int width, int height, shading_sample_input item) -> std::array<double, 4> {
    const double lx = double(item.point.x) - 0.5;
    const double ly = double(item.point.y) - 0.5;
    const int ox = int(std::floor(lx));
    const int oy = int(std::floor(ly));
    const double fx = lx - double(ox);
    const double fy = ly - double(oy);
    const auto steps = std::views::iota(1 - item.reach, item.reach + 1);
    const double total_x = std::ranges::fold_left(steps | std::views::transform([&](int s) { return filter_weight(item.sampling, item.reach, fx - double(s)); }), 0.0, std::plus{});
    const double total_y = std::ranges::fold_left(steps | std::views::transform([&](int s) { return filter_weight(item.sampling, item.reach, fy - double(s)); }), 0.0, std::plus{});
    const auto sum = std::ranges::fold_left(steps, std::array<double, 4>{}, [&](std::array<double, 4> acc, int row) {
        const double wy = filter_weight(item.sampling, item.reach, fy - double(row));
        return std::ranges::fold_left(steps, acc, [&](std::array<double, 4> inner, int col) {
            const double w = wy * filter_weight(item.sampling, item.reach, fx - double(col));
            const auto rx = wrap_index(item.wrap, ox + col, width);
            const auto ry = wrap_index(item.wrap, oy + row, height);
            if (!rx || !ry || w == 0.0) {
                return inner;
            }
            const Color texel = image[std::size_t(*ry * width + *rx)];
            return std::array{inner[0] + w * double(texel[0]), inner[1] + w * double(texel[1]), inner[2] + w * double(texel[2]), inner[3] + w * double(texel[3])};
        });
    });
    const double denom = total_x * total_y;
    return {sum[0] / denom, sum[1] / denom, sum[2] / denom, sum[3] / denom};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quadratic winding agrees with independent polyline crossings including half-open vertices", "[gpu][shading][bezier]") {
    const auto signs = std::views::iota(0U, 8U) | std::views::transform([](unsigned mask) {
                           return Curve{Point{-1, (mask & 1U) ? 1.0F : -1.0F}, Point{2, (mask & 2U) ? 3.0F : -3.0F}, Point{3, (mask & 4U) ? 1.0F : -1.0F}, Point{0, 0}};
                       });
    auto curves = std::ranges::to<std::vector<Curve>>(signs);
    const std::array limits{
        Curve{Point{1, 0}, Point{2, 1}, Point{3, 2}, Point{0, 0}},
        Curve{Point{1, 2}, Point{2, 1}, Point{3, 0}, Point{0, 0}},
        Curve{Point{1, 0}, Point{2, -1}, Point{3, -2}, Point{0, 0}},
        Curve{Point{1, -2}, Point{2, -1}, Point{3, 0}, Point{0, 0}},
        Curve{Point{1, 0}, Point{2, 0}, Point{3, 0}, Point{0, 0}},
        Curve{Point{1, 0}, Point{1, 0}, Point{1, 0}, Point{0, 0}},
        Curve{Point{1, 1}, Point{2, -1}, Point{3, 1}, Point{0, 0}},
        Curve{Point{0.25F, 1}, Point{-1e6F, -1e6F}, Point{-2e6F, -1999999}, Point{0, 0}},
        Curve{Point{2, 1}, Point{-1e6F, -1e6F}, Point{-2e6F, -1999999}, Point{0, 0}},
    };
    curves.append_range(limits);
    const auto actual = probe<Point>("bezier_probe", curves.size(), 1, curves);
    for (const auto [curve, got] : std::views::zip(curves, actual)) {
        CAPTURE(curve);
        CHECK_THAT(got[0], WithinAbs(winding_reference(curve), 0));
    }
}

TEST_CASE("Closed figure-eight and pentagram preserve signed winding under reversed orientation", "[gpu][shading][bezier]") {
    const auto [vertices, point, winding, reverse] = GENERATE(table<std::vector<Point>, Point, int, bool>({
        {{{-2, -1}, {2, -1}, {2, 1}, {-2, 1}}, {0, 0}, -1, false},
        {{{-2, -1}, {2, -1}, {2, 1}, {-2, 1}}, {0, 0}, 1, true},
        {{{-2, -2}, {2, 2}, {-2, 2}, {2, -2}}, {0, 1}, -1, false},
        {{{-2, -2}, {2, 2}, {-2, 2}, {2, -2}}, {0, -1}, 1, false},
        {{{0, 5}, {-3, -4}, {5, 2}, {-5, 2}, {3, -4}}, {0, 0}, -2, false},
        {{{0, 5}, {-3, -4}, {5, 2}, {-5, 2}, {3, -4}}, {0, 0}, 2, true},
        {{{0, 5}, {-3, -4}, {5, 2}, {-5, 2}, {3, -4}}, {0, 6}, 0, false},
    }));
    const auto ordered = reverse ? std::ranges::to<std::vector<Point>>(vertices | std::views::reverse) : vertices;
    const auto curves = std::ranges::to<std::vector<Curve>>(std::views::iota(0UZ, ordered.size()) | std::views::transform([&](std::size_t i) {
                                                                const auto a = ordered[i];
                                                                const auto b = ordered[(i + 1) % ordered.size()];
                                                                return Curve{a, Point{(a[0] + b[0]) / 2, (a[1] + b[1]) / 2}, b, point};
                                                            }));
    const auto actual = probe<Point>("bezier_probe", curves.size(), 1, curves);
    CAPTURE(vertices, point, reverse);
    const auto total = std::ranges::fold_left(actual | std::views::transform([](Point p) { return p[0]; }), 0.0F, std::plus{});
    CHECK_THAT(total, WithinAbs(winding, 0));
}

TEST_CASE("Quadratic closest distance matches golden-section double-precision minimization on the finite curve", "[gpu][shading][bezier]") {
    const std::array curves{
        Curve{Point{-1, 0}, Point{0, 2}, Point{1, 0}, Point{0.15F, 2}},
        Curve{Point{-1, 0}, Point{0, 2}, Point{1, 0}, Point{0, -1}},
        Curve{Point{-1, 0}, Point{0, 2}, Point{1, 0}, Point{0.1F, -1}},
        Curve{Point{-1, 0}, Point{0, 0}, Point{1, 0}, Point{0, 2}},
        Curve{Point{2, 3}, Point{2, 3}, Point{2, 3}, Point{4, 4}},
        Curve{Point{-1, 0}, Point{1, 0}, Point{-1, 0}, Point{0.05F, 0.01F}},
        Curve{Point{-1, 0}, Point{0, 2}, Point{1, 0}, Point{-3, -1}},
        Curve{Point{-1, 0}, Point{0, 2}, Point{1, 0}, Point{3, -1}},
        Curve{Point{-1, 0}, Point{0, 2}, Point{1, 0}, Point{0, 1}},
    };
    const auto actual = probe<Point>("bezier_probe", curves.size(), 1, curves);
    for (const auto [curve, got] : std::views::zip(curves, actual)) {
        CAPTURE(curve);
        REQUIRE(std::isfinite(got[1]));
        CHECK_THAT(double(got[1]), WithinAbs(distance_reference(curve), 1e-5));
    }
}

TEST_CASE("Signed-distance primitives agree with hand-constructed boundaries and widths", "[gpu][shading][fields]") {
    const float heart_scale = 2.0F / (0.25F + std::sqrt(2.0F) / 4.0F);
    const float heart_middle = (0.75F + std::sqrt(2.0F) / 4.0F) * heart_scale / 2.0F;
    const float squircle_diagonal = 2.0F * std::pow(0.5F, 0.25F);
    const float triangle_inradius = 8.0F / (4.0F + std::sqrt(13.0F) + std::sqrt(5.0F));
    const float rounded_corner_gap = 0.5F * triangle_inradius * (1.0F / std::sin(std::atan(2.0F / 3.0F) / 2.0F) - 1.0F);
    const auto cases = std::array{
        std::tuple{primitive(rasm_metal_distance_field_code_empty), Point{0, 0}, Point{inf, 0}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 2, 0}), Point{3, 0}, Point{1, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 2, 0}), Point{0, 0}, Point{-2, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 1, 0}), Point{1.5F, 1.5F}, Point{float(1 / std::sqrt(2.0)), 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 3, 0.5F, 0}), Point{2, 0}, Point{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 3, 4, 0}), Point{0, 3}, Point{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 0.5F, 0}), Point{0.5F, 0.5F}, Point{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 4, 0}), Point{squircle_diagonal, squircle_diagonal}, Point{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_box, {3, 2, 0, 0}), Point{4, 3}, Point{float(std::sqrt(2.0)), 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_box, {3, 2, 0.5F, 0}), Point{3, 2}, Point{float(std::sqrt(2.0) - 1), 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_polygon, {2, 2, 4, 0}), Point{0, 2}, Point{0, float(2 + std::sqrt(2.0))}},
        std::tuple{primitive(rasm_metal_distance_field_code_polygon, {2, 2, 4, 0.5F}), Point{0, 2}, Point{0, float(2 + std::sqrt(2.0) / 2)}},
        std::tuple{primitive(rasm_metal_distance_field_code_polygon, {2, 2, 4, 0}, {0.25F, 0, 0, 0}), Point{0, 0}, Point{float(-0.5 - 1.5 / std::sqrt(2.0)), float(2 + std::sqrt(2.0))}},
        std::tuple{primitive(rasm_metal_distance_field_code_ring, {2, 2, 2, 0.5F}), Point{1.5F, 0}, Point{-0.5F, 1}},
        std::tuple{primitive(rasm_metal_distance_field_code_ring, {2, 2, 2, 0.5F}), Point{0, 0}, Point{1, 1}},
        std::tuple{primitive(rasm_metal_distance_field_code_cross, {3, 2, 0.5F, 0}), Point{2, 0}, Point{-1, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_cross, {3, 2, 0.5F, 0}), Point{2, 2}, Point{1, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_heart, {2, 2, 0, 0}), Point{0, -heart_middle}, Point{0, float(std::sqrt(2.0) / 2) * heart_scale}},
        std::tuple{primitive(rasm_metal_distance_field_code_heart, {2, 2, 0, 0}),
                   Point{0, -heart_middle + 0.25F * heart_scale},
                   Point{-0.25F * heart_scale / std::sqrt(2.0F), float(std::sqrt(2.0) / 2) * heart_scale}},
        std::tuple{primitive(rasm_metal_distance_field_code_triangle, {2, 1, 0.5F, 0}), Point{0, -1.25F}, Point{0.25F, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_triangle, {2, 1, 0.5F, 0.5F}), Point{-2, -1}, Point{rounded_corner_gap, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {-2, 0, 2, 0}, {1, 1, 0, 0}), Point{0, 2}, Point{1, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}), Point{-5, 0}, Point{1, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}), Point{0, 2}, Point{float(0.5 * std::sqrt(15.0) - 1.5), float(3 + 1 / std::sqrt(15.0))}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {0, 0, 0, 0}, {2, 1, 0, 0}), Point{0, 3}, Point{1, 4}},
    };
    const auto instructions = std::ranges::to<std::vector<rasm_metal_field_instruction_parameters>>(cases | std::views::elements<0>);
    const auto points = std::ranges::to<std::vector<Point>>(cases | std::views::elements<1>);
    const auto actual = probe<Point>("primitive_probe", cases.size(), 1, instructions, points);
    for (const auto [test, got] : std::views::zip(cases, actual)) {
        const auto [instruction, point, expected] = test;
        CAPTURE(instruction.code, point, expected);
        check_scalar(got[0], expected[0], 3e-5);
        check_scalar(got[1], expected[1], 3e-5);
    }
}

TEST_CASE("Field Boolean operations preserve ordered signed-distance semantics and morph endpoints", "[gpu][shading][fields]") {
    const std::array fields{Color{-0.25F, 2, 0.25F, 4}, Color{0.25F, 2, -0.25F, 4}, Color{-0.25F, 2, 0.25F, 4}, Color{-0.25F, 2, 0.25F, 4}, Color{inf, 0, -1, 2}};
    const std::array amount{0.0F, 0.0F, 0.5F, 1.0F, 0.5F};
    const std::array expected{
        Point{0.25F, inf}, Point{-0.25F, 4},  Point{-0.25F, 2}, Point{0.25F, 2},   Point{-0.25F, 2}, Point{-0.25F, inf}, Point{-0.25F, 4},  Point{0.25F, 2},    Point{0.25F, 2},
        Point{0.25F, 2},   Point{0.25F, inf}, Point{-0.25F, 4}, Point{-0.125F, 2}, Point{0.25F, 2},  Point{0, 3},        Point{0.25F, inf}, Point{-0.3125F, 4}, Point{0, 2},
        Point{0.3125F, 2}, Point{0.25F, 4},   Point{-inf, inf}, Point{-1, 2},      Point{inf, 0},    Point{inf, 0},      Point{inf, 1},
    };
    const auto actual = probe<Point>("csg_probe", fields.size(), 5, fields, amount);
    for (const auto index : std::views::iota(0UZ, expected.size())) {
        CAPTURE(fields[index / 5], amount[index / 5], index % 5);
        check_scalar(actual[index][0], expected[index][0], 1e-6);
        check_scalar(actual[index][1], expected[index][1], 1e-6);
    }
}

TEST_CASE("Field VM traverses strided affine records at the full eight-sample stack depth", "[gpu][shading][fields]") {
    const auto leaves =
        std::views::iota(0, 8) | std::views::transform([](int i) { return record(primitive(rasm_metal_distance_field_code_ellipse, {1, 1, 2, 0}, {}, {{{2, 0}, {0, 1}, {-3.0F * float(i), 0}}})); });
    auto records = std::ranges::to<std::vector<Field_record>>(leaves);
    records.append_range(std::views::repeat(record(primitive(rasm_metal_distance_field_code_union)), 7));
    const std::array program{rasm_metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = 8}};
    const std::array points{Point{0, 0}, Point{5.25F, 0}, Point{10.5F, 0}, Point{0, 2}};
    const auto actual = probe<Point>("field_vm_probe", points.size(), 1, records, program, points);
    const std::array want{-1.0F, 0.5F, -1.0F, 1.0F};
    for (const auto index : std::views::iota(0UZ, points.size())) {
        CAPTURE(points[index]);
        CHECK_THAT(actual[index], ApproxVec(Point{want[index], 2}, 2e-6, 0));
    }
}

TEST_CASE("Seven halftone screens distribute thresholds uniformly over their unit cells", "[gpu][shading][fields]") {
    constexpr std::uint32_t side = 256;
    constexpr std::size_t area = side * side;
    const auto actual = probe<Point>("spot_probe", 7 * area, 1, std::array{side});
    const auto levels = std::array{0.1F, 0.25F, 0.5F, 0.75F, 0.9F};
    for (const auto spot : std::views::iota(0UZ, 7UZ)) {
        const auto cell = std::span{actual}.subspan(spot * area, area);
        CAPTURE(spot);
        REQUIRE(std::ranges::all_of(cell, [](Point p) { return p[0] >= 0.0F && p[0] <= 1.000001F && p[1] >= 0 && p[1] <= 1; }));
        for (const auto level : levels) {
            CAPTURE(level);
            const double mass = double(std::ranges::count_if(cell, [level](Point p) { return p[0] < level; })) / area;
            CHECK_THAT(mass, WithinAbs(double(level), 0.008));
        }
        const double coverage = std::ranges::fold_left(cell | std::views::transform([](Point p) { return double(p[1]); }), 0.0, std::plus{}) / area;
        CHECK_THAT(coverage, WithinAbs(0.5, 0.008));
    }
}

TEST_CASE("Optical coverage preserves small nonzero optical depths and the branch seam", "[gpu][shading][fields]") {
    const std::array depths{0.0F, 1e-7F, 1e-5F, 0.49F, 0.5F, 0.51F, 10.0F};
    const auto actual = probe<float>("optical_probe", depths.size(), 1, depths);
    for (const auto [depth, got] : std::views::zip(depths, actual)) {
        CAPTURE(depth);
        const double expected = -std::expm1(-double(depth));
        CHECK_THAT(double(got), WithinAbs(expected, std::max(1e-14, expected * 4e-7)));
    }
}

TEST_CASE("Brown-Conrady distortion matches the polynomial and both inverse compositions", "[gpu][shading][distortion]") {
    const std::array lenses{
        rasm_metal_lens_distortion_parameters{.k1 = -0.15F, .k2 = 0.03F, .p1 = 0, .p2 = 0, .k3 = 0.01F, .fold = 2},
        rasm_metal_lens_distortion_parameters{.k1 = 0.2F, .k2 = 0.04F, .p1 = 0, .p2 = 0, .k3 = 0.005F, .fold = inf},
        rasm_metal_lens_distortion_parameters{.k1 = 0.05F, .k2 = 0.02F, .p1 = 0.015F, .p2 = -0.025F, .k3 = -0.002F, .fold = 2},
    };
    const std::array points{Point{0, 0}, Point{0.4F, -0.3F}, Point{-0.6F, 0.25F}, Point{0.2F, 0.7F}};
    const auto cases = std::ranges::to<std::vector<rasm_metal_lens_distortion_parameters>>(std::views::iota(0UZ, lenses.size() * points.size())
                                                                                           | std::views::transform([&](auto i) { return lenses[i / points.size()]; }));
    const auto pixels = std::ranges::to<std::vector<Point>>(std::views::iota(0UZ, lenses.size() * points.size()) | std::views::transform([&](auto i) { return points[i % points.size()]; }));
    const auto actual = probe<Color>("distortion_probe", cases.size(), 4, cases, pixels);
    for (const auto index : std::views::iota(0UZ, cases.size())) {
        const auto lens = cases[index];
        const auto point = pixels[index];
        const auto result = std::span{actual}.subspan(4 * index, 4);
        CAPTURE(lens.k1, lens.k2, lens.p1, lens.p2, lens.k3, point);
        REQUIRE(std::ranges::all_of(result, [](Color p) { return WithinAbs(1, 0).match(double(p[2])); }));
        CHECK_THAT(std::span{result[0]}.first(2), ApproxVec(brown_conrady(lens, point), 2e-6, 0));
        CHECK_THAT(std::span{result[2]}.first(2), ApproxVec(point, 2e-6, 0));
        CHECK_THAT(std::span{result[3]}.first(2), ApproxVec(point, 2e-6, 0));
    }
}

TEST_CASE("Distortion refuses points beyond a radial fold and a singular tangential inverse with no real solution", "[gpu][shading][distortion]") {
    const std::array lenses{
        rasm_metal_lens_distortion_parameters{.k1 = -1.0F, .k2 = 0, .p1 = 0, .p2 = 0, .k3 = 0, .fold = 1.0F / 3.0F},
        rasm_metal_lens_distortion_parameters{.k1 = 0, .k2 = 0, .p1 = 0, .p2 = -1.0F / 6.0F, .k3 = 0, .fold = inf},
    };
    const std::array points{Point{0.9F, 0}, Point{1, 0}};
    const auto result = probe<Color>("distortion_probe", lenses.size(), 4, lenses, points);
    CHECK_THAT(result[0][2], WithinAbs(0, 0));
    CHECK_THAT(result[1][2], WithinAbs(0, 0));
    CHECK_THAT(result[4][2], WithinAbs(1, 0));
    CHECK_THAT(result[4][0], WithinAbs(0.5, 1e-6));
    CHECK_THAT(result[5][2], WithinAbs(0, 0));
    CHECK(std::isfinite(result[5][0]));
    CHECK(std::isfinite(result[5][1]));
}

TEST_CASE("All nine camera projections match independent double-precision ray directions and recover pixels and depths", "[gpu][shading][projection]") {
    const std::array lenses{
        lens_of(rasm_metal_projection_code_rectilinear),
        lens_of(rasm_metal_projection_code_fitted),
        lens_of(rasm_metal_projection_code_orthographic),
        lens_of(rasm_metal_projection_code_equirectangular),
        lens_of(rasm_metal_projection_code_cylindrical),
        lens_of(rasm_metal_projection_code_equidistant),
        lens_of(rasm_metal_projection_code_equisolid),
        lens_of(rasm_metal_projection_code_stereographic),
        lens_of(rasm_metal_projection_code_panini),
        lens_of(rasm_metal_projection_code_panini, 0.4F),
    };
    const std::array pixels{Point{400, 300}, Point{512.5F, 225.5F}, Point{270.5F, 390.5F}};
    const auto cases =
        std::ranges::to<std::vector<rasm_metal_projection_parameters>>(std::views::iota(0UZ, lenses.size() * pixels.size()) | std::views::transform([&](auto i) { return lenses[i / pixels.size()]; }));
    const auto points = std::ranges::to<std::vector<Point>>(std::views::iota(0UZ, lenses.size() * pixels.size()) | std::views::transform([&](auto i) { return pixels[i % pixels.size()]; }));
    const auto actual = probe<Color>("projection_probe", cases.size(), 3, cases, points);
    for (const auto index : std::views::iota(0UZ, cases.size())) {
        const auto lens = cases[index];
        const auto pixel = points[index];
        const auto heading = actual[3 * index];
        const auto projected = actual[3 * index + 1];
        const auto lit = actual[3 * index + 2];
        const auto want_dir = expected_direction(lens, pixel);
        CAPTURE(lens.kind, lens.panini.y, pixel);
        REQUIRE_THAT(heading[3], WithinAbs(1, 0));
        REQUIRE_THAT(projected[3], WithinAbs(1, 0));
        REQUIRE_THAT(lit[1], WithinAbs(1, 0));
        CHECK_THAT(heading, ApproxVec(want_dir, 2e-6, 0));
        CHECK_THAT(std::span{projected}.first(2), ApproxVec(pixel, 2e-4, 0));
        CHECK_THAT(projected[2], WithinAbs(2.5, 1e-6));
        CHECK_THAT(lit[0], WithinAbs(std::pow(want_dir[2], 4), 2e-6));
    }
}

TEST_CASE("Projections refuse zero, behind-camera, out-of-sweep, and nonfinite inputs", "[gpu][shading][projection]") {
    const std::array lens{lens_of(rasm_metal_projection_code_rectilinear)};
    const std::array views{Color{1, 2, -3, 0}, Color{1, 2, 3, 0}, Color{0, 0, 0, 0}, Color{nan, 0, -1, 0}, Color{1, inf, -1, 0}};
    const auto result = probe<Color>("projected_probe", views.size(), 1, lens, views);
    REQUIRE_THAT(result[0][3], WithinAbs(1, 0));
    CHECK_THAT(result[0], ApproxVec(Color{400 + 400 / 3.0F, 300 - 800 / 3.0F, 3, 1}, 2e-4, 0));
    for (const auto index : std::views::iota(1UZ, views.size())) {
        CAPTURE(views[index]);
        CHECK_THAT(result[index][3], WithinAbs(0, 0));
    }
    const std::array invalid_lenses{
        lens_of(rasm_metal_projection_code_rectilinear),
        lens_of(rasm_metal_projection_code_rectilinear),
        lens_of(rasm_metal_projection_code_equidistant),
        lens_of(rasm_metal_projection_code_equisolid),
    };
    const std::array points{Point{nan, 300}, Point{400, inf}, Point{799, 300}, Point{1000, 300}};
    const auto rays = probe<Color>("projection_probe", points.size(), 3, invalid_lenses, points);
    for (const auto i : std::views::iota(0UZ, points.size())) {
        CAPTURE(invalid_lenses[i].kind, points[i]);
        CHECK_THAT(rays[3 * i][3], WithinAbs(0, 0));
        CHECK_THAT(rays[3 * i + 1][3], WithinAbs(0, 0));
        CHECK_THAT(rays[3 * i + 2][1], WithinAbs(0, 0));
    }
}

TEST_CASE("A unit quaternion rotates the basis cyclically without changing lengths or inner products", "[gpu][shading][projection]") {
    const std::array turn{Color{0.5F, 0.5F, 0.5F, 0.5F}};
    const std::array points{Color{1, 0, 0, 0}, Color{0, 1, 0, 0}, Color{0, 0, 1, 0}, Color{2, -3, 4, 0}};
    const std::array expected{Color{0, 1, 0, 0}, Color{0, 0, 1, 0}, Color{1, 0, 0, 0}, Color{4, 2, -3, 0}};
    const auto output = probe<Color>("rotate_probe", points.size(), 1, turn, points);
    for (const auto [point, actual, want] : std::views::zip(points, output, expected)) {
        CAPTURE(point);
        CHECK_THAT(actual, ApproxVec(want, 1e-6, 0));
    }
    for (const auto index : std::views::iota(0UZ, points.size() * points.size())) {
        const auto i = index / points.size();
        const auto j = index % points.size();
        CHECK_THAT(std::inner_product(output[i].begin(), output[i].end(), output[j].begin(), 0.0), WithinAbs(std::inner_product(points[i].begin(), points[i].end(), points[j].begin(), 0.0), 1e-6));
    }
}

TEST_CASE("All wrap and sampling combinations preserve constant texels away from black borders", "[gpu][shading][sampling]") {
    const Color color{0.125F, 0.25F, 0.5F, 0.75F};
    const std::vector<Color> image(64, color);
    const auto cases =
        std::ranges::to<std::vector<shading_sample_input>>(std::views::iota(0UZ, wraps.size() * kernels.size() * 2) | std::views::transform([](std::size_t row) {
                                                               const auto wrap = wraps[row / (kernels.size() * 2)];
                                                               const auto kernel = kernels[(row / 2) % kernels.size()];
                                                               return sample_at(wrap == rasm_metal_wrap_mode_code_black ? Point{3.25F, 4.75F} : Point{-10.25F, 17.75F}, wrap, kernel, 2 + int(row % 2));
                                                           }));
    const auto result = texture_probe<Color>("sample_probe", cases.size(), 2, MTLSizeMake(8, 8, 1), image, cases);
    for (const auto index : std::views::iota(0UZ, cases.size())) {
        CAPTURE(cases[index].point.x, cases[index].point.y, cases[index].wrap, cases[index].sampling, cases[index].reach);
        CHECK_THAT(result[2 * index], ApproxVec(color, 2e-6, 0));
        CHECK_THAT(result[2 * index + 1], ApproxVec(color, 2e-6, 0));
    }
    const std::array<Color, 1> tiny{color};
    const auto tiny_cases = std::ranges::to<std::vector<shading_sample_input>>(
        std::views::iota(0UZ, wraps.size() * kernels.size()) | std::views::transform([](std::size_t row) {
            const auto wrap = wraps[row / kernels.size()];
            return sample_at(wrap == rasm_metal_wrap_mode_code_black ? Point{0.5F, 0.5F} : Point{-2.4F, 5.3F}, wrap, kernels[row % kernels.size()], 3);
        }));
    const auto small = texture_probe<Color>("sample_probe", tiny_cases.size(), 2, MTLSizeMake(1, 1, 1), tiny, tiny_cases);
    for (const auto index : std::views::iota(0UZ, tiny_cases.size())) {
        CAPTURE(tiny_cases[index].point.x, tiny_cases[index].point.y, tiny_cases[index].wrap, tiny_cases[index].sampling);
        CHECK_THAT(small[2 * index], ApproxVec(color, 2e-6, 0));
    }
}

TEST_CASE("Separable linear, cubic, and Lanczos filters match double-precision convolution on an asymmetric image", "[gpu][shading][sampling]") {
    constexpr int width = 5;
    constexpr int height = 4;
    const auto image = std::views::iota(0, width * height)
                       | std::views::transform([](int index) {
                             const int x = index % width;
                             const int y = index / width;
                             return Color{float((x + 1) * (y + 2)) / 30.0F, float(x * x + y) / 25.0F, float((x == 2 && y == 1) ? 1.0 : 0.1 * double(x + y)), 0.85F};
                         })
                       | std::ranges::to<std::vector>();
    const std::array inputs{
        sample_at({2.35F, 1.7F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_linear, 1),
        sample_at({2.35F, 1.7F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_cubic, 2),
        sample_at({2.35F, 1.7F}, rasm_metal_wrap_mode_code_periodic, rasm_metal_sampling_code_lanczos, 2),
        sample_at({0.25F, 3.8F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_lanczos, 3),
        sample_at({0.25F, 0.4F}, rasm_metal_wrap_mode_code_black, rasm_metal_sampling_code_cubic, 2),
    };
    const auto result = texture_probe<Color>("sample_probe", inputs.size(), 2, MTLSizeMake(width, height, 1), image, inputs);
    for (const auto [index, item] : std::views::zip(std::views::iota(0UZ, inputs.size()), inputs)) {
        CAPTURE(item.point.x, item.point.y, item.wrap, item.sampling, item.reach);
        CHECK_THAT(result[2 * index], ApproxVec(convolve_reference(image, width, height, item), 2e-6, 0));
    }
}

TEST_CASE("Negative coordinates distinguish black, clamp, periodic and mirror and nonfinite coordinates sample transparent", "[gpu][shading][sampling]") {
    const std::array image{Color{1, 0, 0, 1}, Color{0, 1, 0, 1}, Color{0, 0, 1, 1}};
    const std::array inputs{
        sample_at({-0.5F, 0.5F}, rasm_metal_wrap_mode_code_black, rasm_metal_sampling_code_nearest, 1),
        sample_at({-0.5F, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_nearest, 1),
        sample_at({-0.5F, 0.5F}, rasm_metal_wrap_mode_code_periodic, rasm_metal_sampling_code_nearest, 1),
        sample_at({-0.5F, 0.5F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_nearest, 1),
        sample_at({-1.5F, 0.5F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_nearest, 1),
        sample_at({3.5F, 0.5F}, rasm_metal_wrap_mode_code_periodic, rasm_metal_sampling_code_nearest, 1),
        sample_at({3.5F, 0.5F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_nearest, 1),
        sample_at({-0.5F, 0.5F}, rasm_metal_wrap_mode_code_black, rasm_metal_sampling_code_linear, 1),
        sample_at({nan, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_nearest, 1),
        sample_at({0.5F, inf}, rasm_metal_wrap_mode_code_periodic, rasm_metal_sampling_code_linear, 1),
        sample_at({nan, 0.5F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_cubic, 2),
        sample_at({inf, 0.5F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_lanczos, 3),
    };
    const std::array want{Color{}, image[0], image[2], image[0], image[1], image[0], image[2], Color{}, Color{}, Color{}, Color{}, Color{}};
    const auto result = texture_probe<Color>("sample_probe", inputs.size(), 2, MTLSizeMake(image.size(), 1, 1), image, inputs);
    for (const auto index : std::views::iota(0UZ, inputs.size())) {
        CAPTURE(inputs[index].point.x, inputs[index].point.y, inputs[index].wrap, inputs[index].sampling);
        CHECK_THAT(result[2 * index], ApproxVec(want[index], 1e-6, 0));
    }
}

TEST_CASE("Signed-lobe reconstruction clamps negative alpha and renormalizes positive overshoot", "[gpu][shading][sampling]") {
    const Color clear{};
    const Color opaque{0.25F, 0.5F, 0.75F, 1};
    const std::array image{opaque, clear, clear, opaque, opaque, clear};
    const std::array inputs{
        sample_at({2, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_cubic, 2),
        sample_at({4, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_cubic, 2),
        sample_at({2, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_lanczos, 3),
        sample_at({4, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_lanczos, 3),
    };
    const auto result = texture_probe<Color>("sample_probe", inputs.size(), 2, MTLSizeMake(image.size(), 1, 1), image, inputs);
    for (const auto offset : std::array{0UZ, 4UZ}) {
        CAPTURE(inputs[offset / 2].sampling);
        REQUIRE(result[offset][3] < 0);
        CHECK_THAT(result[offset + 1], ApproxVec(clear, 1e-6, 0));
        REQUIRE(result[offset + 2][3] > 1);
        CHECK_THAT(result[offset + 3], ApproxVec(opaque, 1e-6, 0));
    }
}

TEST_CASE("PCG vector hashes and unit draws reproduce reference words and strict open-interval bounds", "[gpu][shading][hash]") {
    const std::array inputs{Words{0, 0, 0, 0}, Words{1, 2, 3, 4}, Words{0xFFFFFFFFU, 0x80000000U, 0x12345678U, 0xABCDEF01U}};
    const std::array expected{
        Words{2611992518U, 2833812075U, 1058359340U, 0},
        Words{251852841U, 760645481U, 850445371U, 3542436074U},
        Words{4204755366U, 1223881804U, 1500469937U, 0},
        Words{908250390U, 4044648920U, 3775961919U, 45698095U},
        Words{2203154423U, 2161768596U, 4275445353U, 0},
        Words{1903435025U, 3759552107U, 82729310U, 967546761U},
    };
    const auto result = probe<Words>("pcg_probe", inputs.size(), 2, inputs);
    for (const auto index : std::views::iota(0UZ, expected.size())) {
        CAPTURE(inputs[index / 2], index % 2);
        CHECK(result[index] == expected[index]);
    }
    const std::array boundary_words{0U, 0x1FFU, 0x200U, 0x80000000U, 0xFFFFFFFFU};
    const auto draws = probe<float>("unit_draws_probe", boundary_words.size(), 1, boundary_words);
    CHECK(std::ranges::all_of(draws, [](float draw) { return draw > 0.0F && draw < 1.0F; }));
    CHECK_THAT(draws[0], WithinAbs(double(0x1p-24F), 0));
    CHECK_THAT(draws[1], WithinAbs(double(0x1p-24F), 0));
    CHECK(draws[2] > draws[1]);
    CHECK_THAT(draws[3], WithinAbs(0.5 + double(0x1p-24F), 0));
    CHECK_THAT(draws[4], WithinAbs(double(1.0F - 0x1p-24F), 0));
}

TEST_CASE("Normal inverse CDF and signed-tail inversion agree with double erfc inversion", "[gpu][shading][hash]") {
    const std::array probabilities{1e-6F, 1e-4F, 0.01F, 0.1F, 0.5F, 0.9F, 0.99F, 0.9999F, 1.0F - 1e-6F};
    const auto result = probe<Point>("quantile_probe", probabilities.size(), 1, probabilities);
    for (const auto [p, actual] : std::views::zip(probabilities, result)) {
        CAPTURE(p);
        const double want = [&] {
            const auto interval = std::ranges::fold_left(std::views::iota(0, 64), std::pair{-9.0, 9.0}, [p](auto bounds, int) {
                const double middle = std::midpoint(bounds.first, bounds.second);
                return 0.5 * std::erfc(-middle / std::sqrt(2.0)) < double(p) ? std::pair{middle, bounds.second} : std::pair{bounds.first, middle};
            });
            return std::midpoint(interval.first, interval.second);
        }();
        CHECK_THAT(actual[0], WithinAbs(want, p < 2e-6F ? 0.003 : 8e-5));
        CHECK_THAT(actual[1], WithinAbs(want, 8e-5));
    }
}

TEST_CASE("Summed iris mass recovers the polygon or circle area under squeeze and central obstruction", "[gpu][shading][iris]") {
    const auto [blades, roundness, obstruction, squeeze, radius] = GENERATE(table<int, float, float, float, float>({
        {5, 0, 0, 1, 2.5F},
        {6, 0, 0.3F, 1.5F, 2.5F},
        {7, 1, 0.4F, 2.0F, 2.5F},
        {5, 0.5F, 0.2F, 1.3F, 2.5F},
        {5, 1, 0, 1, 2.5F},
        {5, 1, 1, 1, 2.5F},
        {5, 0, 0, 1, 0},
    }));
    CAPTURE(blades, roundness, obstruction, squeeze, radius);
    const std::array iris{rasm_metal_iris_parameters{.blades = blades, .rotation = 0.23F, .roundness = roundness, .obstruction = obstruction, .squeeze = squeeze, .circumradius = 1}};
    constexpr double half = 0.5;
    constexpr int side = 16;
    const auto boxes = std::ranges::to<std::vector<Color>>(std::views::iota(0, side * side) | std::views::transform([](auto index) {
                                                               const auto x = index / side - side / 2;
                                                               const auto y = index % side - side / 2;
                                                               return Color{float(half * x), float(half * y), float(half * (x + 1)), float(half * (y + 1))};
                                                           }));
    const std::array rule{
        Color{-0.960289856F, 0.101228536F, 0, 0},
        Color{-0.796666477F, 0.222381034F, 0, 0},
        Color{-0.525532410F, 0.313706646F, 0, 0},
        Color{-0.183434642F, 0.362683783F, 0, 0},
        Color{0.183434642F, 0.362683783F, 0, 0},
        Color{0.525532410F, 0.313706646F, 0, 0},
        Color{0.796666477F, 0.222381034F, 0, 0},
        Color{0.960289856F, 0.101228536F, 0, 0},
    };
    const auto result = texture_probe<float>("iris_probe", boxes.size(), 1, MTLSizeMake(rule.size(), 1, 1), rule, iris, std::array{radius}, boxes);
    const double area = std::ranges::fold_left(result, 0.0, std::plus{});
    const double polygon = 0.5 * blades * std::sin(2 * pi / blades);
    const double curvature = double(roundness);
    const double half_chord = curvature * std::sin(pi / blades);
    const double segment = curvature > 0 ? (std::asin(half_chord) - half_chord * std::sqrt(1 - half_chord * half_chord)) / (curvature * curvature) : 0;
    const double unsqueezed = polygon + blades * segment;
    const double expected = unsqueezed * double(radius) * double(radius) * (1.0 - double(obstruction) * double(obstruction)) / double(squeeze);
    CHECK_THAT(area, WithinAbs(expected, 0.025));
    CHECK(std::ranges::all_of(result, [](float mass) { return mass >= 0 && mass <= 0.25001F; }));
}

}
