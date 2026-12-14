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
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/shading/aperture.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "shading_math_probes.metal"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using rasm::test::approx_vec;
using rasm::test::expected_value;
using rasm::test::metal::Buffer_binding;
using rasm::test::metal::checked;
using rasm::test::metal::Compute_error;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::Texture_binding;
using rasm::test::metal::upload_buffer;

// --- [CONSTANTS] -----------------------------------------------------------------------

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

template <typename Output>
auto run_probe(std::string_view entry, std::size_t count, std::size_t elements, std::span<const Texture_binding> textures, const Compute_harness& harness, const auto&... inputs)
    -> std::vector<Output> {
    const auto sources = std::array{upload_buffer(harness, inputs)...};
    const std::vector<std::byte> sentinel(count * elements * sizeof(Output), std::byte{0xFF});
    const auto output = upload_buffer(harness, sentinel);
    std::array<Buffer_binding, sizeof...(inputs) + 1> bindings{Buffer_binding{.index = 0, .buffer = output}};
    std::ranges::transform(
        std::views::indices(sources.size()), std::span{bindings}.template subspan<1>().begin(), [&](std::size_t index) { return Buffer_binding{.index = index + 1, .buffer = sources[index]}; });
    const auto dispatched = harness.dispatch(entry, MTLSizeMake(count, 1, 1), bindings, std::nullopt, textures);
    INFO(dispatched.error_or(Compute_error{}).detail);
    REQUIRE_THAT(dispatched, expected_value());
    return checked(harness.read<Output>(output));
}

template <typename Output>
auto probe(std::string_view entry, std::size_t count, std::size_t elements, const auto&... inputs) -> std::vector<Output> {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        return run_probe<Output>(entry, count, elements, {}, harness, inputs...);
    }
}

template <typename Output>
auto texture_probe(std::string_view entry, std::size_t count, std::size_t elements, MTLSize extent, std::span<const std::array<float, 4>> texels, const auto&... inputs) -> std::vector<Output> {
    REQUIRE(texels.size() == extent.width * extent.height);
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto image = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(texels)));
        const std::array textures{Texture_binding{.index = 0, .texture = image}};
        return run_probe<Output>(entry, count, elements, textures, harness, inputs...);
    }
}

// --- [BEZIER]

constexpr auto complex_point = [](std::array<float, 2> point) static { return std::complex<double>{double(point[0]), double(point[1])}; };

constexpr auto bezier_at = [](const std::array<std::array<float, 2>, 4>& curve, double param) static {
    const double complement = 1.0 - param;
    return complement * complement * complex_point(curve[0]) + 2.0 * complement * param * complex_point(curve[1]) + param * param * complex_point(curve[2]);
};

constexpr auto line_winding = [](std::complex<double> start, std::complex<double> finish) static {
    const bool above = start.imag() > 0;
    const bool next_above = finish.imag() > 0;
    return above != next_above && ((start.real() * finish.imag()) - (finish.real() * start.imag())) / (finish.imag() - start.imag()) > 0 ? (above ? 1 : -1) : 0;
};

constexpr auto winding_reference = [](const std::array<std::array<float, 2>, 4>& curve) static {
    const auto origin = complex_point(curve[3]);
    return std::ranges::fold_left(std::views::indices(samples) | std::views::transform([&](int step) {
        return line_winding(bezier_at(curve, double(step) / samples) - origin, bezier_at(curve, double(step + 1) / samples) - origin);
    }),
        0,
        std::plus{});
};

constexpr auto distance_reference = [](const std::array<std::array<float, 2>, 4>& curve) static {
    const auto target = complex_point(curve[3]);
    const auto dist_sq = [&](double param) { return std::norm(bezier_at(curve, param) - target); };
    const auto best = std::ranges::min(std::views::indices(samples + 1), {}, [&](int step) { return dist_sq(double(step) / samples); });
    const double lo = std::max(0.0, double(best - 1) / samples);
    const double hi = std::min(1.0, double(best + 1) / samples);
    constexpr double inv_phi = 0.6180339887498948482;
    const auto [lower, upper] = std::ranges::fold_left(std::views::indices(48), std::pair{lo, hi}, [&](auto interval, int) {
        const auto [left, right] = interval;
        const double span = right - left;
        const double x1 = right - (inv_phi * span);
        const double x2 = left + (inv_phi * span);
        return dist_sq(x1) < dist_sq(x2) ? std::pair{left, x2} : std::pair{x1, right};
    });
    return std::min({dist_sq(lo), dist_sq(hi), dist_sq(std::midpoint(lower, upper))});
};

// --- [FIELDS]

constexpr auto primitive =
    [](rasm_metal_distance_field_code code, std::array<float, 4> first = {}, std::array<float, 4> second = {}, std::array<std::array<float, 2>, 3> frame = {{{1, 0}, {0, 1}, {0, 0}}}) static {
        return rasm_metal_field_instruction_parameters{
            .code = code,
            .frame = std::bit_cast<rasm_metal_packed_float3x2>(frame),
            .first = std::bit_cast<packed_float4>(first),
            .second = std::bit_cast<packed_float4>(second),
        };
    };

constexpr auto record = [](rasm_metal_field_instruction_parameters instruction) static {
    return Field_record{.header = {.stride = sizeof(Field_record), .reserved = {}}, .instruction = instruction, .reserved = 0};
};

// --- [PROJECTIONS]

constexpr auto lens_of = [](rasm_metal_projection_code kind, float compression = 0.0F) static {
    return rasm_metal_projection_parameters{
        .kind = kind,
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
        .alpha = 0.25F,
    };
};

auto expected_direction(const rasm_metal_projection_parameters& lens, std::array<float, 2> pixel) -> std::array<double, 4> {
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
    case rasm_metal_projection_code_rectilinear:
    case rasm_metal_projection_code_fitted:
        return normalized(wx, wy, -1.0);
    case rasm_metal_projection_code_orthographic:
        return {0.0, 0.0, -1.0, 1.0};
    case rasm_metal_projection_code_equirectangular: {
        const double lon = ((double(pixel[0]) / width) - 0.5) * 2.0 * std::numbers::pi;
        const double lat = (0.5 - (double(pixel[1]) / height)) * std::numbers::pi;
        return {std::sin(lon) * std::cos(lat), std::sin(lat), -std::cos(lon) * std::cos(lat), 1.0};
    }
    case rasm_metal_projection_code_cylindrical: {
        const double lat = std::atan(wy);
        return {std::sin(wx) * std::cos(lat), std::sin(lat), -std::cos(wx) * std::cos(lat), 1.0};
    }
    case rasm_metal_projection_code_equidistant:
        return spherical(radius * double(lens.sweep) / circle, az);
    case rasm_metal_projection_code_equisolid:
        return spherical(2.0 * std::asin(radius / (2.0 * double(lens.focal_ratio))), az);
    case rasm_metal_projection_code_stereographic:
        return spherical(2.0 * std::atan(radius * 2.0 * std::tan(double(lens.sweep) / 4.0)), az);
    case rasm_metal_projection_code_panini: {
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

constexpr auto brown_conrady = [](rasm_metal_lens_distortion_parameters lens, std::array<float, 2> point) static {
    const auto px = double(point[0]);
    const auto py = double(point[1]);
    const double r2 = (px * px) + (py * py);
    const double factor = 1 + (double(lens.k1) * r2) + (double(lens.k2) * r2 * r2) + (double(lens.k3) * r2 * r2 * r2);
    return std::array{
        (px * factor) + (2 * double(lens.p1) * px * py) + (double(lens.p2) * ((3 * px * px) + (py * py))),
        (py * factor) + (double(lens.p1) * ((px * px) + (3 * py * py))) + (2 * double(lens.p2) * px * py),
    };
};

// --- [NOISE]

constexpr auto axes = [](auto axis_value) static { return std::array{axis_value(0U), axis_value(1U), axis_value(2U), axis_value(3U)}; };

constexpr auto pcg3d = [](std::array<std::uint32_t, 3> seed) static {
    const auto turned = [](std::array<std::uint32_t, 3> words) static {
        const std::uint32_t first = words[0] + (words[1] * words[2]);
        const std::uint32_t second = words[1] + (words[2] * first);
        return std::array{first, second, words[2] + (first * second)};
    };
    const auto mixed = turned({(seed[0] * 1664525U) + 1013904223U, (seed[1] * 1664525U) + 1013904223U, (seed[2] * 1664525U) + 1013904223U});
    return turned({mixed[0] ^ (mixed[0] >> 16U), mixed[1] ^ (mixed[1] >> 16U), mixed[2] ^ (mixed[2] >> 16U)});
};

auto cell_words(std::array<int, 4> cell, std::uint32_t field) -> std::array<std::uint32_t, 4> {
    const auto words = axes([&cell](std::size_t axis) { return std::uint32_t(cell[axis]); });
    const auto hashed = pcg3d({words[0], words[1], pcg3d({words[2], words[3], field})[0]});
    return {hashed[0], hashed[1], hashed[2], pcg3d(hashed)[0]};
}

auto cell_draws(std::array<int, 4> cell, std::uint32_t field) -> std::array<double, 4> {
    const auto words = cell_words(cell, field);
    return axes([&words](std::size_t axis) { return (double(words[axis] >> 9U) + 0.5) * 0x1p-23; });
}

auto neighborhood(std::size_t rank, int first, int span) {
    const auto places = axes([span](std::size_t axis) { return int(std::pow(span, axis)); });
    return std::views::indices(int(std::pow(span, rank)))
           | std::views::transform([=](int at) { return axes([&](std::size_t axis) { return axis < rank ? first + ((at / places[axis]) % span) : 0; }); });
}

auto moved(std::array<int, 4> cell, std::array<int, 4> offset) -> std::array<int, 4> {
    return axes([&](std::size_t axis) { return cell[axis] + offset[axis]; });
}

auto perlin_gradient(std::size_t rank, std::uint32_t word, std::array<double, 4> offset) -> double {
    const auto signed_by = [word](unsigned bit, double value) { return ((word >> bit) & 1U) != 0U ? -value : value; };
    const auto [along_x, along_y, along_z, along_w] = offset;
    const std::uint32_t low = word & 15U;
    const std::uint32_t wide = word & 31U;
    return std::array{
        signed_by(3U, double(1U + (word & 7U)) * along_x),
        signed_by(0U, (word & 7U) < 4U ? along_x : along_y) + signed_by(1U, 2.0 * ((word & 7U) < 4U ? along_y : along_x)),
        signed_by(0U, low < 8U ? along_x : along_y) + signed_by(1U, low < 4U ? along_y : (low == 12U || low == 14U ? along_x : along_z)),
        signed_by(0U, wide < 24U ? along_x : along_y) + signed_by(1U, wide < 16U ? along_y : along_z) + signed_by(2U, wide < 8U ? along_z : along_w),
    }[rank - 1U];
}

auto perlin(std::size_t rank, std::array<float, 4> point, std::uint32_t field) -> double {
    constexpr std::array scales{0.25, 0.6616, 0.982, 0.8344};
    constexpr std::array unused_bits{28U, 29U, 28U, 27U};
    const auto shift = cell_draws({}, field);
    const auto placed = axes([&](std::size_t axis) {
        const float folded = std::fmod(point[axis], 100000.0F) + (std::abs(point[axis]) >= 1e6F ? 0.5F : 0.0F);
        return axis < rank ? double(folded + (100.0F * (1.0F + float(shift[axis])))) : 0.0;
    });
    const auto cell = axes([&placed](std::size_t axis) { return int(std::floor(placed[axis])); });
    const auto local = axes([&](std::size_t axis) { return placed[axis] - double(cell[axis]); });
    return scales[rank - 1U] * std::ranges::fold_left(neighborhood(rank, 0, 2), 0.0, [&](double sum, std::array<int, 4> corner) {
        const auto weights = axes([&](std::size_t axis) {
            const double along = local[axis];
            const double fade = along * along * along * ((along * ((6.0 * along) - 15.0)) + 10.0);
            return corner[axis] == 1 ? fade : 1.0 - fade;
        });
        const auto offset = axes([&](std::size_t axis) { return local[axis] - double(corner[axis]); });
        return sum + (weights[0] * weights[1] * weights[2] * weights[3] * perlin_gradient(rank, cell_words(moved(cell, corner), field)[0] >> unused_bits[rank - 1U], offset));
    });
}

auto placed(const shading_noise_input& item) -> std::array<float, 4> { return {item.point.x, item.point.y, item.point.z, item.point.w}; }

auto fractal_reference(const shading_noise_input& item) -> double {
    const auto [detail, roughness, lacunarity] = item.source.octaves;
    const auto whole = std::size_t(detail) + 1U;
    const double part = double(detail) - std::floor(double(detail));
    const auto offset = double(item.source.perlin.offset);
    const auto gain = double(item.source.perlin.gain);
    const auto point = placed(item);
    const auto levels = std::views::indices(whole + 1U) | std::views::transform([&](std::size_t octave) {
        const float scale = std::pow(lacunarity, float(octave));
        return std::pair{
            std::pow(double(roughness), double(octave)), perlin(std::size_t(item.source.dimensions), axes([&](std::size_t axis) { return point[axis] * scale; }), pcg3d({item.field, 1U, 0U})[0])};
    }) | std::ranges::to<std::vector>();
    const std::span octaves{levels};
    const auto [last_amplitude, last_level] = levels.back();
    const auto grown = [&](std::span<const std::pair<double, double>> taken, double initial, double shift) {
        return std::ranges::fold_left(taken, initial, [shift](double held, const auto& octave) { return held * (1.0 + (octave.first * (octave.second + shift))); })
               * (1.0 + (part * last_amplitude * (last_level + shift)));
    };
    switch (item.source.perlin.fractal) {
    case rasm_metal_fractal_code_fbm: {
        const auto mean = [](std::span<const std::pair<double, double>> taken) {
            const auto sums =
                std::ranges::fold_left(taken, std::pair{0.0, 0.0}, [](auto held, const auto& octave) { return std::pair{held.first + (octave.first * octave.second), held.second + octave.first}; });
            return sums.first / sums.second;
        };
        return 0.5 + (0.5 * std::lerp(mean(octaves.first(whole)), mean(octaves), part));
    }
    case rasm_metal_fractal_code_multifractal:
        return grown(octaves.first(whole), 1.0, 0.0);
    case rasm_metal_fractal_code_hetero_terrain:
        return grown(octaves.subspan(1U, whole - 1U), offset + levels.front().second, offset);
    case rasm_metal_fractal_code_hybrid_multifractal: {
        const auto signal = [offset](const auto& octave) { return octave.first * (octave.second + offset); };
        const auto [value, weight] = std::ranges::fold_left(octaves.first(whole), std::pair{0.0, 1.0}, [&](auto held, const auto& octave) {
            const double raised = std::min(held.second, 1.0) * signal(octave);
            return std::pair{held.first + raised, gain * raised};
        });
        return value + (part * std::min(weight, 1.0) * signal(levels.back()));
    }
    case rasm_metal_fractal_code_ridged_multifractal:
        return std::ranges::fold_left(octaves.first(whole), std::pair{0.0, 1.0 / gain}, [&](auto held, const auto& octave) {
            const double crest = (offset - std::abs(octave.second)) * (offset - std::abs(octave.second)) * std::clamp(held.second * gain, 0.0, 1.0);
            return std::pair{held.first + (octave.first * crest), crest};
        }).first;
    }
}

auto voronoi_reference(const shading_noise_input& item) -> double {
    const auto rank = std::size_t(item.source.dimensions);
    const auto exponent = double(item.source.voronoi.exponent);
    const auto randomness = double(item.source.voronoi.randomness);
    const double reach = 0.5 + (0.5 * randomness);
    const auto point = placed(item);
    const auto cell = axes([&](std::size_t axis) { return axis < rank ? int(std::floor(point[axis])) : 0; });
    const auto toward = neighborhood(rank, -2, 5) | std::views::transform([&](std::array<int, 4> offset) {
        const auto site = cell_draws(moved(cell, offset), item.field);
        return axes([&](std::size_t axis) { return axis < rank ? double(cell[axis] + offset[axis]) + (site[axis] * randomness) - double(point[axis]) : 0.0; });
    }) | std::ranges::to<std::vector>();
    const auto squared = [](std::array<double, 4> delta) static { return std::inner_product(delta.begin(), delta.end(), delta.begin(), 0.0); };
    const auto metric = [&](std::array<double, 4> delta) {
        const double largest = std::ranges::max(delta | std::views::transform([](double value) static { return std::abs(value); }));
        const double powers = std::ranges::fold_left(delta, 0.0, [exponent](double sum, double value) { return sum + std::pow(std::abs(value), exponent); });
        return std::isinf(exponent) ? largest : std::pow(powers / double(rank), 1.0 / exponent);
    };
    const auto closest = std::ranges::min(toward, {}, squared);
    const auto border = [&](std::array<double, 4> other) {
        const auto normal = axes([&](std::size_t axis) { return other[axis] - closest[axis]; });
        const double length = std::sqrt(squared(normal));
        return length == 0.0 ? std::numeric_limits<double>::infinity() : (squared(other) - squared(closest)) / (2.0 * length);
    };
    const auto distances = [&] {
        auto measured = toward | std::views::transform(metric) | std::ranges::to<std::vector>();
        std::ranges::partial_sort(measured, measured.begin() + 2);
        return measured;
    }();
    switch (item.source.voronoi.feature) {
    case rasm_metal_voronoi_feature_code_f1:
        return distances[0] / reach;
    case rasm_metal_voronoi_feature_code_f2:
        return distances[1] / (2.0 * reach);
    case rasm_metal_voronoi_feature_code_distance_to_edge:
        return std::ranges::min(toward | std::views::transform(border)) / reach;
    case rasm_metal_voronoi_feature_code_n_sphere_radius:
        return std::numeric_limits<double>::quiet_NaN();
    }
}

auto gabor_reference(const shading_noise_input& item) -> double {
    constexpr int impulses = 8;
    const auto point = placed(item);
    const auto cell = axes([&](std::size_t axis) { return axis < 2U ? int(std::floor(point[axis])) : 0; });
    const double sum = std::ranges::fold_left(std::views::indices(impulses * 9), 0.0, [&](double held, int impulse) {
        const int index = impulse / 9;
        const auto offset = neighborhood(2U, -1, 3)[impulse % 9];
        const auto center = cell_draws(moved(cell, offset), pcg3d({item.field, 2U * std::uint32_t(index), 0U})[0]);
        const auto turn = cell_draws(moved(cell, offset), pcg3d({item.field, (2U * std::uint32_t(index)) + 1U, 0U})[0])[0];
        const std::complex<double> reach{double(point[0]) - double(cell[0] + offset[0]) - center[0], double(point[1]) - double(cell[1] + offset[1]) - center[1]};
        const double angle = double(item.source.gabor.orientation) + ((turn - 0.5) * std::numbers::pi * (1.0 - double(item.source.gabor.anisotropy)));
        const double window = std::exp(-std::numbers::pi * std::norm(reach)) * (0.5 + (0.5 * std::cos(std::numbers::pi * std::norm(reach))));
        const double wave = std::sin(2.0 * std::numbers::pi * double(item.source.gabor.frequency) * (reach * std::polar(1.0, -angle)).real());
        return std::norm(reach) < 1.0 ? held + (center[3] < 0.5 ? -window * wave : window * wave) : held;
    });
    return 0.5 + (0.5 * sum / (6.0 * std::sqrt(impulses * 0.5 * 0.25)));
}

auto noise_reference(const shading_noise_input& item) -> double {
    switch (item.source.basis) {
    case rasm_metal_noise_basis_code_perlin:
        return fractal_reference(item);
    case rasm_metal_noise_basis_code_voronoi:
        return voronoi_reference(item);
    case rasm_metal_noise_basis_code_gabor:
        return gabor_reference(item);
    case rasm_metal_noise_basis_code_magic:
    case rasm_metal_noise_basis_code_wave:
    case rasm_metal_noise_basis_code_white:
        return std::numeric_limits<double>::quiet_NaN();
    }
}

// --- [COLOR]

auto transformed(const std::array<std::array<double, 3>, 3>& rows, std::array<double, 3> value) -> std::array<double, 3> {
    const auto dot = [&value](const std::array<double, 3>& row) { return std::inner_product(row.begin(), row.end(), value.begin(), 0.0); };
    return {dot(rows[0]), dot(rows[1]), dot(rows[2])};
}

auto oklab(std::array<double, 3> rgb) -> std::array<double, 3> {
    const auto cone = transformed({{{0.4122214708, 0.5363325363, 0.0514459929}, {0.2119034982, 0.6806995451, 0.1073969566}, {0.0883024619, 0.2817188376, 0.6299787005}}}, rgb);
    return transformed({{{0.2104542553, 0.7936177850, -0.0040720468}, {1.9779984951, -2.4285922050, 0.4505937099}, {0.0259040371, 0.7827717662, -0.8086757660}}},
        {std::cbrt(cone[0]), std::cbrt(cone[1]), std::cbrt(cone[2])});
}

auto linear_srgb(double lightness, std::complex<double> chroma) -> std::array<double, 3> {
    const auto cone = transformed({{{1.0, 0.3963377774, 0.2158037573}, {1.0, -0.1055613458, -0.0638541728}, {1.0, -0.0894841775, -1.2914855480}}}, {lightness, chroma.real(), chroma.imag()});
    return transformed({{{4.0767416621, -3.3077115913, 0.2309699292}, {-1.2684380046, 2.6097574011, -0.3413193965}, {-0.0041960863, -0.7034186147, 1.7076147010}}},
        {std::pow(cone[0], 3), std::pow(cone[1], 3), std::pow(cone[2], 3)});
}

constexpr auto encoded_srgb = [](double value) static { return value <= 0.0031308 ? 12.92 * value : (1.055 * std::pow(value, 1.0 / 2.4)) - 0.055; };

auto mix_reference(const shading_mix_input& item) -> std::array<double, 3> {
    const auto from = oklab({double(item.from.x), double(item.from.y), double(item.from.z)});
    const auto to = oklab({double(item.to.x), double(item.to.y), double(item.to.z)});
    const std::complex<double> start{from[1], from[2]};
    const std::complex<double> end{to[1], to[2]};
    const auto amount = double(item.amount);
    const double chroma = std::lerp(std::abs(start), std::abs(end), amount);
    const double share = chroma == 0.0 ? 0.0 : amount * std::abs(end) / chroma;
    const auto rgb = linear_srgb(std::lerp(from[0], to[0], amount), std::polar(chroma, std::arg(start) + (share * std::arg(end * std::conj(start)))));
    return {encoded_srgb(std::max(rgb[0], 0.0)), encoded_srgb(std::max(rgb[1], 0.0)), encoded_srgb(std::max(rgb[2], 0.0))};
}

// --- [SAMPLING]

constexpr auto sample_at = [](std::array<float, 2> point, rasm_metal_wrap_mode_code wrap, rasm_metal_sampling_code sampling, int reach) static {
    return shading_sample_input{.point = std::bit_cast<packed_float2>(point), .sampling = sampling, .wrap = wrap, .reach = reach};
};

auto filter_weight(rasm_metal_sampling_code sampling, int reach, double delta) -> double {
    const double dist = std::abs(delta);
    switch (sampling) {
    case rasm_metal_sampling_code_nearest:
        return dist < 0.5 ? 1.0 : 0.0;
    case rasm_metal_sampling_code_linear:
        return std::max(1.0 - dist, 0.0);
    case rasm_metal_sampling_code_cubic: {
        constexpr double slope = -0.75;
        return dist < 1.0   ? ((slope + 2.0) * dist * dist * dist) - ((slope + 3.0) * dist * dist) + 1.0
               : dist < 2.0 ? (slope * dist * dist * dist) - (5.0 * slope * dist * dist) + (8.0 * slope * dist) - (4.0 * slope)
                            : 0.0;
    }
    case rasm_metal_sampling_code_lanczos:
        return dist == 0.0            ? 1.0
               : dist < double(reach) ? double(reach) * std::sin(std::numbers::pi * dist) * std::sin(std::numbers::pi * dist / double(reach)) / (std::numbers::pi * std::numbers::pi * dist * dist)
                                      : 0.0;
    }
}

auto wrap_index(rasm_metal_wrap_mode_code wrap, int index, int size) -> std::optional<int> {
    switch (wrap) {
    case rasm_metal_wrap_mode_code_black:
        return index >= 0 && index < size ? std::optional{index} : std::nullopt;
    case rasm_metal_wrap_mode_code_clamp:
        return std::clamp(index, 0, size - 1);
    case rasm_metal_wrap_mode_code_periodic: {
        const int rem = index % size;
        return rem < 0 ? rem + size : rem;
    }
    case rasm_metal_wrap_mode_code_mirror: {
        const int period = 2 * size;
        const int rem = ((index % period) + period) % period;
        return rem < size ? rem : period - 1 - rem;
    }
    }
}

auto convolve_reference(std::span<const std::array<float, 4>> image, int width, int height, shading_sample_input item) -> std::array<double, 4> {
    const double lx = double(item.point.x) - 0.5;
    const double ly = double(item.point.y) - 0.5;
    const auto ox = int(std::floor(lx));
    const auto oy = int(std::floor(ly));
    const double fx = lx - double(ox);
    const double fy = ly - double(oy);
    const auto steps = std::views::iota(1 - item.reach, item.reach + 1);
    const double total_x = std::ranges::fold_left(steps | std::views::transform([&](int tap) { return filter_weight(item.sampling, item.reach, fx - double(tap)); }), 0.0, std::plus{});
    const double total_y = std::ranges::fold_left(steps | std::views::transform([&](int tap) { return filter_weight(item.sampling, item.reach, fy - double(tap)); }), 0.0, std::plus{});
    const auto sum = std::ranges::fold_left(steps, std::array<double, 4>{}, [&](std::array<double, 4> acc, int row) {
        const double wy = filter_weight(item.sampling, item.reach, fy - double(row));
        return std::ranges::fold_left(steps, acc, [&](std::array<double, 4> inner, int col) {
            const double weight = wy * filter_weight(item.sampling, item.reach, fx - double(col));
            const auto rx = wrap_index(item.wrap, ox + col, width);
            const auto ry = wrap_index(item.wrap, oy + row, height);
            return rx && ry && weight != 0.0 ? [&] {
                const std::array<float, 4> texel = image[(std::size_t(*ry) * std::size_t(width)) + std::size_t(*rx)];
                return std::array{
                    inner[0] + (weight * double(texel[0])),
                    inner[1] + (weight * double(texel[1])),
                    inner[2] + (weight * double(texel[2])),
                    inner[3] + (weight * double(texel[3])),
                };
            }()
                                             : inner;
        });
    });
    const double denom = total_x * total_y;
    return {sum[0] / denom, sum[1] / denom, sum[2] / denom, sum[3] / denom};
}

auto check_spot_screen(std::span<const std::array<float, 2>> cell, std::size_t spot, std::size_t area) -> void {
    constexpr std::array levels{0.1F, 0.25F, 0.5F, 0.75F, 0.9F};
    CAPTURE(spot);
    REQUIRE(std::ranges::all_of(cell, [](std::array<float, 2> sample) { return sample[0] >= 0.0F && sample[0] <= 1.000001F && sample[1] >= 0 && sample[1] <= 1; }));
    std::ranges::for_each(levels, [&](const auto level) {
        CAPTURE(level);
        const double mass = double(std::ranges::count_if(cell, [level](std::array<float, 2> sample) { return sample[0] < level; })) / double(area);
        CHECK_THAT(mass, WithinAbs(double(level), 0.008));
    });
    const double coverage = std::ranges::fold_left(cell | std::views::transform([](std::array<float, 2> sample) { return double(sample[1]); }), 0.0, std::plus{}) / double(area);
    CHECK_THAT(coverage, WithinAbs(0.5, 0.008));
}

auto check_distortion_case(const rasm_metal_lens_distortion_parameters& lens, std::array<float, 2> point, std::span<const std::array<float, 4>> result) -> void {
    CAPTURE(lens.k1, lens.k2, lens.p1, lens.p2, lens.k3, point);
    REQUIRE(std::ranges::all_of(result, [](std::array<float, 4> sample) { return WithinAbs(1, 0).match(double(sample[2])); }));
    CHECK_THAT(std::span{result[0]}.first(2), approx_vec(brown_conrady(lens, point), 2e-6, 0));
    CHECK_THAT(std::span{result[2]}.first(2), approx_vec(point, 2e-6, 0));
    CHECK_THAT(std::span{result[3]}.first(2), approx_vec(point, 2e-6, 0));
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quadratic winding agrees with independent polyline crossings including half-open vertices", "[gpu][shading][bezier]") {
    const auto signs = std::views::indices(8U) | std::views::transform([](unsigned mask) {
        return std::array{
            std::array<float, 2>{-1, (mask & 1U) ? 1.0F : -1.0F},
            std::array<float, 2>{2, (mask & 2U) ? 3.0F : -3.0F},
            std::array<float, 2>{3, (mask & 4U) ? 1.0F : -1.0F},
            std::array<float, 2>{0, 0},
        };
    });
    auto curves = std::ranges::to<std::vector<std::array<std::array<float, 2>, 4>>>(signs);
    const std::array limits{
        std::array{std::array<float, 2>{1, 0}, std::array<float, 2>{2, 1}, std::array<float, 2>{3, 2}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 2}, std::array<float, 2>{2, 1}, std::array<float, 2>{3, 0}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 0}, std::array<float, 2>{2, -1}, std::array<float, 2>{3, -2}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, -2}, std::array<float, 2>{2, -1}, std::array<float, 2>{3, 0}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 0}, std::array<float, 2>{2, 0}, std::array<float, 2>{3, 0}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 1}, std::array<float, 2>{2, -1}, std::array<float, 2>{3, 1}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{0.25F, 1}, std::array<float, 2>{-1e6F, -1e6F}, std::array<float, 2>{-2e6F, -1999999}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{2, 1}, std::array<float, 2>{-1e6F, -1e6F}, std::array<float, 2>{-2e6F, -1999999}, std::array<float, 2>{0, 0}},
    };
    curves.append_range(limits);
    const auto actual = probe<std::array<float, 2>>("bezier_probe", curves.size(), 1, curves);
    std::ranges::for_each(std::views::zip(curves, actual), [&](const auto& entry) {
        const auto [curve, got] = entry;
        CAPTURE(curve);
        CHECK_THAT(got[0], WithinAbs(winding_reference(curve), 0));
    });
}

TEST_CASE("Quadratic closest distance matches golden-section double-precision minimization on the finite curve", "[gpu][shading][bezier]") {
    const std::array curves{
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array<float, 2>{0.15F, 2}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, -1}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array<float, 2>{0.1F, -1}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, 2}},
        std::array{std::array<float, 2>{2, 3}, std::array<float, 2>{2, 3}, std::array<float, 2>{2, 3}, std::array<float, 2>{4, 4}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{-1, 0}, std::array<float, 2>{0.05F, 0.01F}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array<float, 2>{-3, -1}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array<float, 2>{3, -1}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, 1}},
    };
    const auto actual = probe<std::array<float, 2>>("bezier_probe", curves.size(), 1, curves);
    std::ranges::for_each(std::views::zip(curves, actual), [&](const auto& entry) {
        const auto [curve, got] = entry;
        CAPTURE(curve);
        REQUIRE(std::isfinite(got[1]));
        CHECK_THAT(double(got[1]), WithinAbs(distance_reference(curve), 1e-5));
    });
}

TEST_CASE("Signed-distance primitives agree with hand-constructed boundaries and widths", "[gpu][shading][fields]") {
    const float heart_scale = 2.0F / (0.25F + (std::numbers::sqrt2_v<float> / 4.0F));
    const float heart_middle = (0.75F + (std::numbers::sqrt2_v<float> / 4.0F)) * heart_scale / 2.0F;
    const float squircle_diagonal = 2.0F * std::pow(0.5F, 0.25F);
    const float triangle_inradius = 8.0F / (4.0F + std::sqrt(13.0F) + std::sqrt(5.0F));
    const float rounded_corner_gap = 0.5F * triangle_inradius * ((1.0F / std::sin(std::atan(2.0F / 3.0F) / 2.0F)) - 1.0F);
    const auto cases = std::array{
        std::tuple{primitive(rasm_metal_distance_field_code_empty), std::array<float, 2>{0, 0}, std::array<float, 2>{inf, 0}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 2, 0}), std::array<float, 2>{3, 0}, std::array<float, 2>{1, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 2, 0}), std::array<float, 2>{0, 0}, std::array<float, 2>{-2, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 1, 0}), std::array<float, 2>{1.5F, 1.5F}, std::array<float, 2>{float(1 / std::numbers::sqrt2), 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 3, 0.5F, 0}), std::array<float, 2>{2, 0}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 3, 4, 0}), std::array<float, 2>{0, 3}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 0.5F, 0}), std::array<float, 2>{0.5F, 0.5F}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_ellipse, {2, 2, 4, 0}), std::array<float, 2>{squircle_diagonal, squircle_diagonal}, std::array<float, 2>{0, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_box, {3, 2, 0, 0}), std::array<float, 2>{4, 3}, std::array<float, 2>{std::numbers::sqrt2_v<float>, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_box, {3, 2, 0.5F, 0}), std::array<float, 2>{3, 2}, std::array<float, 2>{float(std::numbers::sqrt2 - 1), 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_polygon, {2, 2, 4, 0}), std::array<float, 2>{0, 2}, std::array<float, 2>{0, float(2 + std::numbers::sqrt2)}},
        std::tuple{primitive(rasm_metal_distance_field_code_polygon, {2, 2, 4, 0.5F}), std::array<float, 2>{0, 2}, std::array<float, 2>{0, float(2 + (std::numbers::sqrt2 / 2))}},
        std::tuple{primitive(rasm_metal_distance_field_code_polygon, {2, 2, 4, 0}, {0.25F, 0, 0, 0}),
            std::array<float, 2>{0, 0},
            std::array<float, 2>{float(-0.5 - (1.5 / std::numbers::sqrt2)), float(2 + std::numbers::sqrt2)}},
        std::tuple{primitive(rasm_metal_distance_field_code_ring, {2, 2, 2, 0.5F}), std::array<float, 2>{1.5F, 0}, std::array<float, 2>{-0.5F, 1}},
        std::tuple{primitive(rasm_metal_distance_field_code_ring, {2, 2, 2, 0.5F}), std::array<float, 2>{0, 0}, std::array<float, 2>{1, 1}},
        std::tuple{primitive(rasm_metal_distance_field_code_cross, {3, 2, 0.5F, 0}), std::array<float, 2>{2, 0}, std::array<float, 2>{-1, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_cross, {3, 2, 0.5F, 0}), std::array<float, 2>{2, 2}, std::array<float, 2>{1, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_heart, {2, 2, 0, 0}), std::array<float, 2>{0, -heart_middle}, std::array<float, 2>{0, float(std::numbers::sqrt2 / 2) * heart_scale}},
        std::tuple{primitive(rasm_metal_distance_field_code_heart, {2, 2, 0, 0}),
            std::array<float, 2>{0, -heart_middle + (0.25F * heart_scale)},
            std::array<float, 2>{-0.25F * heart_scale / std::numbers::sqrt2_v<float>, float(std::numbers::sqrt2 / 2) * heart_scale}},
        std::tuple{primitive(rasm_metal_distance_field_code_triangle, {2, 1, 0.5F, 0}), std::array<float, 2>{0, -1.25F}, std::array<float, 2>{0.25F, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_triangle, {2, 1, 0.5F, 0.5F}), std::array<float, 2>{-2, -1}, std::array<float, 2>{rounded_corner_gap, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {-2, 0, 2, 0}, {1, 1, 0, 0}), std::array<float, 2>{0, 2}, std::array<float, 2>{1, 2}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}), std::array<float, 2>{-5, 0}, std::array<float, 2>{1, 4}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {-2, 0, 2, 0}, {2, 1, 0, 0}),
            std::array<float, 2>{0, 2},
            std::array<float, 2>{float((0.5 * std::sqrt(15.0)) - 1.5), float(3 + (1 / std::sqrt(15.0)))}},
        std::tuple{primitive(rasm_metal_distance_field_code_capsule, {0, 0, 0, 0}, {2, 1, 0, 0}), std::array<float, 2>{0, 3}, std::array<float, 2>{1, 4}},
    };
    const auto instructions = std::ranges::to<std::vector<rasm_metal_field_instruction_parameters>>(cases | std::views::elements<0>);
    const auto points = std::ranges::to<std::vector<std::array<float, 2>>>(cases | std::views::elements<1>);
    const auto actual = probe<std::array<float, 2>>("primitive_probe", cases.size(), 1, instructions, points);
    std::ranges::for_each(std::views::zip(cases, actual), [&](const auto& entry) {
        const auto [test, got] = entry;
        const auto [instruction, point, expected] = test;
        CAPTURE(instruction.code, point, expected);
        CHECK_THAT(double(got[0]), WithinAbs(double(expected[0]), 3e-5));
        CHECK_THAT(double(got[1]), WithinAbs(double(expected[1]), 3e-5));
    });
}

TEST_CASE("Field Boolean operations preserve ordered signed-distance semantics and morph endpoints", "[gpu][shading][fields]") {
    const std::array fields{
        std::array<float, 4>{-0.25F, 2, 0.25F, 4},
        std::array<float, 4>{0.25F, 2, -0.25F, 4},
        std::array<float, 4>{-0.25F, 2, 0.25F, 4},
        std::array<float, 4>{-0.25F, 2, 0.25F, 4},
        std::array<float, 4>{inf, 0, -1, 2},
    };
    const std::array amount{0.0F, 0.0F, 0.5F, 1.0F, 0.5F};
    const std::array expected{
        std::array<float, 2>{0.25F, inf},
        std::array<float, 2>{-0.25F, 4},
        std::array<float, 2>{-0.25F, 2},
        std::array<float, 2>{0.25F, 2},
        std::array<float, 2>{-0.25F, 2},
        std::array<float, 2>{-0.25F, inf},
        std::array<float, 2>{-0.25F, 4},
        std::array<float, 2>{0.25F, 2},
        std::array<float, 2>{0.25F, 2},
        std::array<float, 2>{0.25F, 2},
        std::array<float, 2>{0.25F, inf},
        std::array<float, 2>{-0.25F, 4},
        std::array<float, 2>{-0.125F, 2},
        std::array<float, 2>{0.25F, 2},
        std::array<float, 2>{0, 3},
        std::array<float, 2>{0.25F, inf},
        std::array<float, 2>{-0.3125F, 4},
        std::array<float, 2>{0, 2},
        std::array<float, 2>{0.3125F, 2},
        std::array<float, 2>{0.25F, 4},
        std::array<float, 2>{-inf, inf},
        std::array<float, 2>{-1, 2},
        std::array<float, 2>{inf, 0},
        std::array<float, 2>{inf, 0},
        std::array<float, 2>{inf, 1},
    };
    const auto actual = probe<std::array<float, 2>>("csg_probe", fields.size(), 5, fields, amount);
    std::ranges::for_each(std::views::indices(expected.size()), [&](const auto index) {
        CAPTURE(fields[index / 5], amount[index / 5], index % 5);
        CHECK_THAT(double(actual[index][0]), WithinAbs(double(expected[index][0]), 1e-6));
        CHECK_THAT(double(actual[index][1]), WithinAbs(double(expected[index][1]), 1e-6));
    });
}

TEST_CASE("Field VM traverses strided affine records at the full eight-sample stack depth", "[gpu][shading][fields]") {
    const auto leaves = std::views::indices(8)
                        | std::views::transform([](int leaf) { return record(primitive(rasm_metal_distance_field_code_ellipse, {1, 1, 2, 0}, {}, {{{2, 0}, {0, 1}, {-3.0F * float(leaf), 0}}})); });
    auto records = std::ranges::to<std::vector<Field_record>>(leaves);
    records.append_range(std::views::repeat(record(primitive(rasm_metal_distance_field_code_union)), 7));
    const std::array program{rasm_metal_field_program_parameters{.count = static_cast<std::uint32_t>(records.size()), .depth = 8}};
    const std::array points{std::array<float, 2>{0, 0}, std::array<float, 2>{5.25F, 0}, std::array<float, 2>{10.5F, 0}, std::array<float, 2>{0, 2}};
    const auto actual = probe<std::array<float, 2>>("field_vm_probe", points.size(), 1, records, program, points);
    const std::array want{-1.0F, 0.5F, -1.0F, 1.0F};
    std::ranges::for_each(std::views::indices(points.size()), [&](const auto index) {
        CAPTURE(points[index]);
        CHECK_THAT(actual[index], approx_vec(std::array<float, 2>{want[index], 2}, 2e-6, 0));
    });
}

TEST_CASE("Seven halftone screens distribute thresholds uniformly over their unit cells", "[gpu][shading][fields]") {
    constexpr std::uint32_t side = 256;
    constexpr std::size_t area = std::size_t{side} * std::size_t{side};
    const auto actual = probe<std::array<float, 2>>("spot_probe", 7 * area, 1, std::array{side});
    std::ranges::for_each(std::views::indices(7UZ), [&](const auto spot) { check_spot_screen(std::span{actual}.subspan(spot * area, area), spot, area); });
}

TEST_CASE("Optical coverage preserves small nonzero optical depths and the branch seam", "[gpu][shading][fields]") {
    const std::array depths{0.0F, 1e-7F, 1e-5F, 0.49F, 0.5F, 0.51F, 10.0F};
    const auto actual = probe<float>("optical_probe", depths.size(), 1, depths);
    std::ranges::for_each(std::views::zip(depths, actual), [&](const auto& entry) {
        const auto [depth, got] = entry;
        CAPTURE(depth);
        const double expected = -std::expm1(-double(depth));
        CHECK_THAT(double(got), WithinAbs(expected, std::max(1e-14, expected * 4e-7)));
    });
}

TEST_CASE("Brown-Conrady distortion matches the polynomial and both inverse compositions", "[gpu][shading][distortion]") {
    const std::array lenses{
        rasm_metal_lens_distortion_parameters{.k1 = -0.15F, .k2 = 0.03F, .p1 = 0, .p2 = 0, .k3 = 0.01F, .fold = 2},
        rasm_metal_lens_distortion_parameters{.k1 = 0.2F, .k2 = 0.04F, .p1 = 0, .p2 = 0, .k3 = 0.005F, .fold = inf},
        rasm_metal_lens_distortion_parameters{.k1 = 0.05F, .k2 = 0.02F, .p1 = 0.015F, .p2 = -0.025F, .k3 = -0.002F, .fold = 2},
    };
    const std::array points{std::array<float, 2>{0, 0}, std::array<float, 2>{0.4F, -0.3F}, std::array<float, 2>{-0.6F, 0.25F}, std::array<float, 2>{0.2F, 0.7F}};
    const auto cases = std::ranges::to<std::vector<rasm_metal_lens_distortion_parameters>>(
        std::views::indices(lenses.size() * points.size()) | std::views::transform([&](auto idx) { return lenses[idx / points.size()]; }));
    const auto pixels =
        std::ranges::to<std::vector<std::array<float, 2>>>(std::views::indices(lenses.size() * points.size()) | std::views::transform([&](auto idx) { return points[idx % points.size()]; }));
    const auto actual = probe<std::array<float, 4>>("distortion_probe", cases.size(), 4, cases, pixels);
    std::ranges::for_each(std::views::indices(cases.size()), [&](const auto index) { check_distortion_case(cases[index], pixels[index], std::span{actual}.subspan(4 * index, 4)); });
}

TEST_CASE("Distortion refuses points beyond a radial fold and a singular tangential inverse with no real solution", "[gpu][shading][distortion]") {
    const std::array lenses{
        rasm_metal_lens_distortion_parameters{.k1 = -1.0F, .k2 = 0, .p1 = 0, .p2 = 0, .k3 = 0, .fold = 1.0F / 3.0F},
        rasm_metal_lens_distortion_parameters{.k1 = 0, .k2 = 0, .p1 = 0, .p2 = -1.0F / 6.0F, .k3 = 0, .fold = inf},
    };
    const std::array points{std::array<float, 2>{0.9F, 0}, std::array<float, 2>{1, 0}};
    const auto result = probe<std::array<float, 4>>("distortion_probe", lenses.size(), 4, lenses, points);
    CHECK_THAT(result[0][2], WithinAbs(0, 0));
    CHECK_THAT(result[1][2], WithinAbs(0, 0));
    CHECK_THAT(result[4][2], WithinAbs(1, 0));
    CHECK_THAT(result[4][0], WithinAbs(0.5, 1e-6));
    CHECK_THAT(result[5][2], WithinAbs(0, 0));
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
    const std::array pixels{std::array<float, 2>{400, 300}, std::array<float, 2>{512.5F, 225.5F}, std::array<float, 2>{270.5F, 390.5F}};
    const auto cases = std::ranges::to<std::vector<rasm_metal_projection_parameters>>(
        std::views::indices(lenses.size() * pixels.size()) | std::views::transform([&](auto idx) { return lenses[idx / pixels.size()]; }));
    const auto points =
        std::ranges::to<std::vector<std::array<float, 2>>>(std::views::indices(lenses.size() * pixels.size()) | std::views::transform([&](auto idx) { return pixels[idx % pixels.size()]; }));
    const auto actual = probe<std::array<float, 4>>("projection_probe", cases.size(), 3, cases, points);
    std::ranges::for_each(std::views::indices(cases.size()), [&](const auto index) {
        const auto lens = cases[index];
        const auto pixel = points[index];
        const auto heading = actual[3 * index];
        const auto projected = actual[(3 * index) + 1];
        const auto lit = actual[(3 * index) + 2];
        const auto want_dir = expected_direction(lens, pixel);
        CAPTURE(lens.kind, lens.panini.y, pixel);
        REQUIRE_THAT(heading[3], WithinAbs(1, 0));
        REQUIRE_THAT(projected[3], WithinAbs(1, 0));
        REQUIRE_THAT(lit[1], WithinAbs(1, 0));
        CHECK_THAT(heading, approx_vec(want_dir, 2e-6, 0));
        CHECK_THAT(std::span{projected}.first(2), approx_vec(pixel, 2e-4, 0));
        CHECK_THAT(projected[2], WithinAbs(2.5, 1e-6));
        CHECK_THAT(lit[0], WithinAbs(std::pow(want_dir[2], 4), 2e-6));
    });
}

TEST_CASE("Projections refuse zero, behind-camera, out-of-sweep, and nonfinite inputs", "[gpu][shading][projection]") {
    const std::array lens{lens_of(rasm_metal_projection_code_rectilinear)};
    const std::array views{
        std::array<float, 4>{1, 2, -3, 0},
        std::array<float, 4>{1, 2, 3, 0},
        std::array<float, 4>{0, 0, 0, 0},
        std::array<float, 4>{nan, 0, -1, 0},
        std::array<float, 4>{1, inf, -1, 0},
    };
    const auto result = probe<std::array<float, 4>>("projected_probe", views.size(), 1, lens, views);
    REQUIRE_THAT(result[0][3], WithinAbs(1, 0));
    CHECK_THAT(result[0], approx_vec(std::array<float, 4>{400 + (400 / 3.0F), 300 - (800 / 3.0F), 3, 1}, 2e-4, 0));
    std::ranges::for_each(std::views::iota(1UZ, views.size()), [&](const auto index) {
        CAPTURE(views[index]);
        CHECK_THAT(result[index][3], WithinAbs(0, 0));
    });
    const std::array invalid_lenses{
        lens_of(rasm_metal_projection_code_rectilinear),
        lens_of(rasm_metal_projection_code_rectilinear),
        lens_of(rasm_metal_projection_code_equidistant),
        lens_of(rasm_metal_projection_code_equisolid),
    };
    const std::array points{std::array<float, 2>{nan, 300}, std::array<float, 2>{400, inf}, std::array<float, 2>{799, 300}, std::array<float, 2>{1000, 300}};
    const auto rays = probe<std::array<float, 4>>("projection_probe", points.size(), 3, invalid_lenses, points);
    std::ranges::for_each(std::views::indices(points.size()), [&](const auto index) {
        CAPTURE(invalid_lenses[index].kind, points[index]);
        CHECK_THAT(rays[3 * index][3], WithinAbs(0, 0));
        CHECK_THAT(rays[(3 * index) + 1][3], WithinAbs(0, 0));
        CHECK_THAT(rays[(3 * index) + 2][1], WithinAbs(0, 0));
    });
}

TEST_CASE("A unit quaternion rotates the basis cyclically", "[gpu][shading][projection]") {
    const std::array turn{std::array<float, 4>{0.5F, 0.5F, 0.5F, 0.5F}};
    const std::array points{std::array<float, 4>{1, 0, 0, 0}, std::array<float, 4>{0, 1, 0, 0}, std::array<float, 4>{0, 0, 1, 0}};
    const std::array expected{std::array<float, 4>{0, 1, 0, 0}, std::array<float, 4>{0, 0, 1, 0}, std::array<float, 4>{1, 0, 0, 0}};
    const auto output = probe<std::array<float, 4>>("rotate_probe", points.size(), 1, turn, points);
    std::ranges::for_each(std::views::zip(points, output, expected), [&](const auto& entry) {
        const auto [point, actual, want] = entry;
        CAPTURE(point);
        CHECK_THAT(actual, approx_vec(want, 1e-6, 0));
    });
}

TEST_CASE("Separable linear, cubic, and Lanczos filters match double-precision convolution across every border rule on an asymmetric image", "[gpu][shading][sampling]") {
    constexpr int width = 5;
    constexpr int height = 4;
    const auto image = std::views::indices(width * height) | std::views::transform([](int index) {
        const int col = index % width;
        const int row = index / width;
        return std::array<float, 4>{float((col + 1) * (row + 2)) / 30.0F, float((col * col) + row) / 25.0F, float((col == 2 && row == 1) ? 1.0 : 0.1 * double(col + row)), 0.85F};
    }) | std::ranges::to<std::vector>();
    const std::array inputs{
        sample_at({2.35F, 1.7F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_linear, 1),
        sample_at({-0.6F, 4.3F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_cubic, 2),
        sample_at({4.9F, -0.7F}, rasm_metal_wrap_mode_code_periodic, rasm_metal_sampling_code_lanczos, 2),
        sample_at({0.25F, 3.8F}, rasm_metal_wrap_mode_code_mirror, rasm_metal_sampling_code_lanczos, 3),
        sample_at({0.25F, 0.4F}, rasm_metal_wrap_mode_code_black, rasm_metal_sampling_code_cubic, 2),
    };
    const auto result = texture_probe<std::array<float, 4>>("sample_probe", inputs.size(), 2, MTLSizeMake(width, height, 1), image, inputs);
    std::ranges::for_each(std::views::zip(std::views::indices(inputs.size()), inputs), [&](const auto& entry) {
        const auto [index, item] = entry;
        CAPTURE(item.point.x, item.point.y, item.wrap, item.sampling, item.reach);
        CHECK_THAT(result[2 * index], approx_vec(convolve_reference(image, width, height, item), 2e-6, 0));
    });
}

TEST_CASE("Negative coordinates distinguish black, clamp, periodic and mirror and nonfinite coordinates sample transparent", "[gpu][shading][sampling]") {
    const std::array image{std::array<float, 4>{1, 0, 0, 1}, std::array<float, 4>{0, 1, 0, 1}, std::array<float, 4>{0, 0, 1, 1}};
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
    const std::array want{
        std::array<float, 4>{},
        image[0],
        image[2],
        image[0],
        image[1],
        image[0],
        image[2],
        std::array<float, 4>{},
        std::array<float, 4>{},
        std::array<float, 4>{},
        std::array<float, 4>{},
        std::array<float, 4>{},
    };
    const auto result = texture_probe<std::array<float, 4>>("sample_probe", inputs.size(), 2, MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(std::views::indices(inputs.size()), [&](const auto index) {
        CAPTURE(inputs[index].point.x, inputs[index].point.y, inputs[index].wrap, inputs[index].sampling);
        CHECK_THAT(result[2 * index], approx_vec(want[index], 1e-6, 0));
    });
}

TEST_CASE("Signed-lobe reconstruction clamps negative alpha and renormalizes positive overshoot", "[gpu][shading][sampling]") {
    const std::array<float, 4> clear{};
    const std::array<float, 4> opaque{0.25F, 0.5F, 0.75F, 1};
    const std::array image{opaque, clear, clear, opaque, opaque, clear};
    const std::array inputs{
        sample_at({2, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_cubic, 2),
        sample_at({4, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_cubic, 2),
        sample_at({2, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_lanczos, 3),
        sample_at({4, 0.5F}, rasm_metal_wrap_mode_code_clamp, rasm_metal_sampling_code_lanczos, 3),
    };
    const auto result = texture_probe<std::array<float, 4>>("sample_probe", inputs.size(), 2, MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(std::array{0UZ, 4UZ}, [&](const auto offset) {
        CAPTURE(inputs[offset / 2].sampling);
        REQUIRE(result[offset][3] < 0);
        CHECK_THAT(result[offset + 1], approx_vec(clear, 1e-6, 0));
        REQUIRE(result[offset + 2][3] > 1);
        CHECK_THAT(result[offset + 3], approx_vec(opaque, 1e-6, 0));
    });
}

TEST_CASE("Noise of every rank, fractal, cell feature, and wavelet reproduces double-precision reference values", "[gpu][shading][noise]") {
    constexpr rasm_metal_octaves_parameters single{.detail = 0, .roughness = 0.5F, .lacunarity = 2};
    constexpr rasm_metal_octaves_parameters several{.detail = 2.5F, .roughness = 0.625F, .lacunarity = 2.5F};
    constexpr std::array<float, 4> near{3.625F, -7.3125F, 12.1875F, -0.6875F};
    constexpr rasm_metal_perlin_parameters smooth{.fractal = rasm_metal_fractal_code_fbm, .offset = 0, .gain = 0};
    constexpr rasm_metal_voronoi_parameters nearest{.feature = rasm_metal_voronoi_feature_code_f1, .exponent = 2, .randomness = 1, .smoothness = 0};
    const auto item = [](int rank,
                          rasm_metal_noise_basis_code basis,
                          rasm_metal_octaves_parameters octaves,
                          rasm_metal_perlin_parameters perlin,
                          rasm_metal_voronoi_parameters voronoi,
                          std::array<float, 4> point) static {
        return shading_noise_input{
            .source =
                {
                    .scale_x = 1,
                    .scale_y = 1,
                    .drift_x = 0,
                    .drift_y = 0,
                    .evolution = 0,
                    .octaves = octaves,
                    .distortion = 0,
                    .dimensions = rank,
                    .basis = basis,
                    .perlin = perlin,
                    .voronoi = voronoi,
                    .gabor = {.frequency = 2.25F, .anisotropy = 0.25F, .orientation = 0.6F},
                    .magic = {.depth = 1},
                    .wave = {.type = rasm_metal_wave_type_code_bands, .profile = rasm_metal_wave_profile_code_sine, .phase = 0, .detail_scale = 1},
                },
            .point = std::bit_cast<packed_float4>(point),
            .field = 0x9E3779B9U,
        };
    };
    const auto gradient = [&](int rank, std::array<float, 4> point) { return item(rank, rasm_metal_noise_basis_code_perlin, single, smooth, nearest, point); };
    const auto fractal = [&](rasm_metal_fractal_code kind, float offset) {
        return item(3, rasm_metal_noise_basis_code_perlin, several, {.fractal = kind, .offset = offset, .gain = 1.5F}, nearest, near);
    };
    const auto voronoi = [&](rasm_metal_voronoi_feature_code feature, float exponent) {
        return item(2, rasm_metal_noise_basis_code_voronoi, single, smooth, {.feature = feature, .exponent = exponent, .randomness = 0.875F, .smoothness = 0}, near);
    };
    const std::array inputs{
        gradient(1, near),
        gradient(2, near),
        gradient(3, near),
        gradient(4, near),
        gradient(2, {1234567.25F, -345678.75F, 0, 0}),
        fractal(rasm_metal_fractal_code_fbm, 0),
        fractal(rasm_metal_fractal_code_multifractal, 0),
        fractal(rasm_metal_fractal_code_hetero_terrain, 0.75F),
        fractal(rasm_metal_fractal_code_hybrid_multifractal, 0.75F),
        fractal(rasm_metal_fractal_code_ridged_multifractal, 0.75F),
        voronoi(rasm_metal_voronoi_feature_code_f1, 1),
        voronoi(rasm_metal_voronoi_feature_code_f1, 2),
        voronoi(rasm_metal_voronoi_feature_code_f1, inf),
        voronoi(rasm_metal_voronoi_feature_code_f2, 1),
        voronoi(rasm_metal_voronoi_feature_code_f2, 2),
        voronoi(rasm_metal_voronoi_feature_code_f2, inf),
        voronoi(rasm_metal_voronoi_feature_code_distance_to_edge, 2),
        item(2, rasm_metal_noise_basis_code_gabor, single, smooth, nearest, near),
    };
    const auto result = probe<float>("noise_probe", inputs.size(), 1, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.source.basis, input.source.dimensions, input.source.perlin.fractal, input.source.voronoi.feature, input.source.voronoi.exponent, input.point.x);
        CHECK_THAT(double(actual), WithinAbs(noise_reference(input), 1e-5));
    });
}

TEST_CASE("Perceptual mixing turns the hue by its chroma share from gray and near-gray colors", "[gpu][shading][color]") {
    const auto color = [](double lightness, double chroma, double degrees) static {
        const auto rgb = linear_srgb(lightness, std::polar(chroma, degrees * std::numbers::pi / 180.0));
        return std::bit_cast<packed_float4>(std::array{float(rgb[0]), float(rgb[1]), float(rgb[2]), 1.0F});
    };
    const auto inputs = std::views::indices(9UZ) | std::views::transform([&color](std::size_t row) {
        return shading_mix_input{.from = color(0.5, std::array{0.0, 5e-4, 0.06}[row / 3U], 30), .to = color(0.7, 0.09, 200), .amount = std::array{0.0F, 0.5F, 1.0F}[row % 3U]};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("perceptual_probe", inputs.size(), 1, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.from.x, input.from.y, input.from.z, input.amount);
        const std::array shown{encoded_srgb(double(actual[0])), encoded_srgb(double(actual[1])), encoded_srgb(double(actual[2]))};
        CHECK_THAT(shown, approx_vec(mix_reference(input), 0.5 / 255.0, 0));
    });
}

TEST_CASE("A convex lens leans its normal by the slope of its own height", "[gpu][shading][optics]") {
    constexpr float reach = 0.25F;
    const std::array inputs{
        shading_lens_input{.point = {52, 5}, .corner_radius = 24, .continuous = 0},
        shading_lens_input{.point = {-20, -33}, .corner_radius = 24, .continuous = 0},
        shading_lens_input{.point = {47, -28}, .corner_radius = 24, .continuous = 0},
        shading_lens_input{.point = {52, 5}, .corner_radius = 24, .continuous = 1},
        shading_lens_input{.point = {47, -28}, .corner_radius = 24, .continuous = 1},
    };
    const auto result = probe<std::array<float, 4>>("lens_probe", inputs.size(), 1, inputs, std::array{reach});
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [input, actual] = entry;
        CAPTURE(input.point.x, input.point.y, input.continuous);
        REQUIRE(std::hypot(actual[2], actual[3]) > 0.05F);
        CHECK_THAT(double(actual[0]), WithinAbs(double(actual[2]), 1e-3));
        CHECK_THAT(double(actual[1]), WithinAbs(double(actual[3]), 1e-3));
    });
}

TEST_CASE("PCG vector hashes and unit draws reproduce reference words and strict open-interval bounds", "[gpu][shading][hash]") {
    const std::array inputs{std::array<std::uint32_t, 4>{0, 0, 0, 0}, std::array<std::uint32_t, 4>{1, 2, 3, 4}, std::array<std::uint32_t, 4>{0xFFFFFFFFU, 0x80000000U, 0x12345678U, 0xABCDEF01U}};
    const std::array expected{
        std::array<std::uint32_t, 4>{2611992518U, 2833812075U, 1058359340U, 0},
        std::array<std::uint32_t, 4>{251852841U, 760645481U, 850445371U, 3542436074U},
        std::array<std::uint32_t, 4>{4204755366U, 1223881804U, 1500469937U, 0},
        std::array<std::uint32_t, 4>{908250390U, 4044648920U, 3775961919U, 45698095U},
        std::array<std::uint32_t, 4>{2203154423U, 2161768596U, 4275445353U, 0},
        std::array<std::uint32_t, 4>{1903435025U, 3759552107U, 82729310U, 967546761U},
    };
    const auto result = probe<std::array<std::uint32_t, 4>>("pcg_probe", inputs.size(), 2, inputs);
    std::ranges::for_each(std::views::indices(expected.size()), [&](const auto index) {
        CAPTURE(inputs[index / 2], index % 2);
        CHECK(result[index] == expected[index]);
    });
    const std::array boundary_words{0U, 0x1FFU, 0x200U, 0x80000000U, 0xFFFFFFFFU};
    const auto draws = probe<float>("unit_draws_probe", boundary_words.size(), 1, boundary_words);
    CHECK(std::ranges::all_of(draws, [](float draw) { return draw > 0.0F && draw < 1.0F; }));
    CHECK_THAT(draws[0], WithinAbs(double(0x1p-24F), 0));
    CHECK_THAT(draws[1], WithinAbs(double(0x1p-24F), 0));
    CHECK(draws[2] > draws[1]);
    CHECK_THAT(draws[3], WithinAbs(0.5 + double(0x1p-24F), 0));
    CHECK_THAT(draws[4], WithinAbs(double(1.0F - 0x1p-24F), 0));
}

TEST_CASE("Normal inverse CDF and signed-tail inversion return to their probability down to tails below the ulp of one", "[gpu][shading][hash]") {
    const std::array probabilities{0x1p-28F, 0x1p-26F, 1e-6F, 1e-4F, 0.01F, 0.1F, 0.5F, 0.9F, 0.99F, 0.9999F, 1.0F - 1e-6F};
    const auto result = probe<std::array<float, 2>>("quantile_probe", probabilities.size(), 1, probabilities);
    std::ranges::for_each(std::views::zip(probabilities, result), [](const auto& entry) static {
        const auto [prob, actual] = entry;
        CAPTURE(prob);
        const double tail = std::min(double(prob), 1.0 - double(prob));
        const double side = prob <= 0.5F ? -1.0 : 1.0;
        CHECK_THAT(0.5 * std::erfc(side * double(actual[0]) / std::numbers::sqrt2), WithinRel(tail, 1e-3));
        CHECK_THAT(0.5 * std::erfc(side * double(actual[1]) / std::numbers::sqrt2), WithinRel(tail, 1e-3));
    });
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
    const auto boxes = std::ranges::to<std::vector<std::array<float, 4>>>(std::views::indices(side * side) | std::views::transform([](auto index) {
        const auto col = (index / side) - (side / 2);
        const auto row = (index % side) - (side / 2);
        return std::array<float, 4>{float(half * col), float(half * row), float(half * (col + 1)), float(half * (row + 1))};
    }));
    const std::array rule{
        std::array<float, 4>{-0.960289856F, 0.101228536F, 0, 0},
        std::array<float, 4>{-0.796666477F, 0.222381034F, 0, 0},
        std::array<float, 4>{-0.525532410F, 0.313706646F, 0, 0},
        std::array<float, 4>{-0.183434642F, 0.362683783F, 0, 0},
        std::array<float, 4>{0.183434642F, 0.362683783F, 0, 0},
        std::array<float, 4>{0.525532410F, 0.313706646F, 0, 0},
        std::array<float, 4>{0.796666477F, 0.222381034F, 0, 0},
        std::array<float, 4>{0.960289856F, 0.101228536F, 0, 0},
    };
    const auto result = texture_probe<float>("iris_probe", boxes.size(), 1, MTLSizeMake(rule.size(), 1, 1), rule, iris, std::array{radius}, boxes);
    const double area = std::ranges::fold_left(result, 0.0, std::plus{});
    const double polygon = 0.5 * blades * std::sin(2 * std::numbers::pi / blades);
    const auto curvature = double(roundness);
    const double half_chord = curvature * std::sin(std::numbers::pi / blades);
    const double segment = curvature > 0 ? (std::asin(half_chord) - (half_chord * std::sqrt(1 - (half_chord * half_chord)))) / (curvature * curvature) : 0;
    const double unsqueezed = polygon + (blades * segment);
    const double expected = unsqueezed * double(radius) * double(radius) * (1.0 - (double(obstruction) * double(obstruction))) / double(squeeze);
    CHECK_THAT(area, WithinAbs(expected, 0.025));
    CHECK(std::ranges::all_of(result, [](float mass) { return mass >= 0 && mass <= 0.25001F; }));
}

TEST_CASE("Inverse error function evaluates its own argument including exact endpoint infinities", "[gpu][shading][quantile]") {
    constexpr std::array inputs{-1.0F, -0.98F, -0.75F, -0.125F, 0.0F, 0.125F, 0.75F, 0.98F, 1.0F};
    const auto result = probe<float>("erfinv_probe", inputs.size(), 1, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& observation) static {
        const auto [value, actual] = observation;
        CAPTURE(value);
        CHECK_THAT(std::erf(double(actual)), WithinAbs(double(value), 2e-6));
    });
    CHECK_THAT(double(result.front()), WithinAbs(double(-inf), 0));
    CHECK_THAT(double(result.back()), WithinAbs(double(inf), 0));
}

TEST_CASE("Coverage association keeps finite tiny positive alpha and stored association retains hidden color", "[gpu][shading][alpha]") {
    constexpr float tiny = 0x1p-14F;
    constexpr std::array colors{std::array<float, 4>{tiny, 0.0F, tiny, tiny}, std::array<float, 4>{0.25F, 0.5F, 0.75F, 0.0F}};
    const auto result = probe<std::array<float, 4>>("association_probe", colors.size(), 3, colors);
    CHECK_THAT(result[0], approx_vec(std::array<float, 4>{1.0F, 0.0F, 1.0F, tiny}, 1e-7, 1e-7));
    CHECK_THAT(result[1], approx_vec(colors[0], 1e-7, 1e-7));
    CHECK_THAT(result[2], approx_vec(std::array<float, 4>{1.0F, 0.0F, 1.0F, tiny}, 1e-7, 1e-7));
    CHECK_THAT(result[3], approx_vec(std::array<float, 4>{}, 1e-7, 1e-7));
    CHECK_THAT(result[4], approx_vec(std::array<float, 4>{}, 1e-7, 1e-7));
    CHECK_THAT(result[5], approx_vec(colors[1], 1e-7, 1e-7));
}

TEST_CASE("Half-precision shared blends integrate source-only, overlap and backdrop-only premultiplied regions", "[gpu][shading][blend]") {
    constexpr std::array colors{std::array<float, 4>{0.125F, 0.25F, 0.375F, 0.5F}, std::array<float, 4>{0.1875F, 0.0625F, 0.125F, 0.25F}};
    constexpr std::array<uint32_t, 3> modes{blending_mode_code_normal, blending_mode_code_screen, blending_mode_code_multiply};
    const auto result = probe<std::array<float, 4>>("blend_alpha_probe", modes.size(), 1, colors, modes);
    CHECK_THAT(result[0], approx_vec(std::array<float, 4>{0.28125F, 0.25F, 0.40625F, 0.625F}, 1e-5, 1e-5));
    CHECK_THAT(result[1], approx_vec(std::array<float, 4>{0.2890625F, 0.296875F, 0.453125F, 0.625F}, 1e-5, 1e-5));
    CHECK_THAT(result[2], approx_vec(std::array<float, 4>{0.2109375F, 0.234375F, 0.390625F, 0.625F}, 1e-5, 1e-5));
}

TEST_CASE("Five optical materials reproduce published indices and disperse blue before red while conserving straight color through translucent samples", "[gpu][shading][optics]") {
    constexpr std::array<uint32_t, 5> materials{0U, 1U, 2U, 3U, 4U};
    const auto result = probe<std::array<float, 4>>("spectral_probe", materials.size(), 5, materials);
    constexpr std::array published{
        std::array{1.52238, 1.51680, 1.51432},
        std::array{1.52860, 1.52249, 1.51982},
        std::array{1.80645, 1.78472, 1.77596},
        std::array{2.4354, 2.4175, 2.4099},
        std::array{1.33712, 1.33300, 1.33115},
    };
    const double theta = std::asin(0.6);
    const double refracted = std::asin(std::sin(theta) / 1.5);
    const double alpha = 0.75 - (0.05 * 12.0 * std::sin(theta - refracted));
    std::ranges::for_each(std::views::indices(materials.size()), [&](std::size_t material) {
        CAPTURE(material);
        CHECK_THAT(std::span{result[material * 5U]}.first(3), approx_vec(published[material], 5e-4, 0));
        const auto& colored = result[(material * 5U) + 1U];
        CHECK(colored[3] > 0.0F);
        CHECK_THAT(colored, approx_vec(std::array<float, 4>{0.25F * colored[3], 0.5F * colored[3], 0.75F * colored[3], colored[3]}, 2e-6, 2e-6));
        const auto& neutral = result[(material * 5U) + 2U];
        CHECK(neutral[0] > neutral[1]);
        CHECK(neutral[1] > neutral[2]);
        CHECK_THAT(neutral[3], WithinAbs(1.0, 1e-6));
        CHECK_THAT(result[(material * 5U) + 3U], approx_vec(std::array{0.25 * alpha, 0.5 * alpha, 0.75 * alpha, alpha}, 2e-6, 2e-6));
        CHECK_THAT(result[(material * 5U) + 4U], approx_vec(std::array<float, 4>{0.1875F, 0.375F, 0.5625F, 0.75F}, 2e-6, 2e-6));
    });
}

}
