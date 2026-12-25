#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/fields.h"
#include "../../shading/perceptual.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float root_three = 1.7320508F;
constexpr constant uint color_field_points = 1U << 13U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Gradient_kind_code : uint32_t { gradient_kind_code_linear, gradient_kind_code_radial, gradient_kind_code_angular, gradient_kind_code_box } Gradient_kind_code;

typedef enum Grid_pattern_code : uint32_t {
    grid_pattern_code_lines,
    grid_pattern_code_checker,
    grid_pattern_code_brick,
    grid_pattern_code_dots,
    grid_pattern_code_hexagon,
    grid_pattern_code_triangle
} Grid_pattern_code;

typedef struct Ramp_bins {
    metal_wave_profile_code profile;
    float offset;
    float duty;
} Ramp_bins;

typedef struct Ramp_gradient {
    metal_packed_float3x2 frame;
    packed_float2 extent;
    Gradient_kind_code kind;
#ifdef __METAL_VERSION__
    auto wrap() const -> metal_wrap_mode_code { return kind == gradient_kind_code_angular ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; }

    template <int N>
    auto operator()(const Dual<N> x, const Dual<N> y) const -> Dual<N> {
        const Dual<N> across = x * (1.0F / extent.x);
        const Dual<N> up = y * (1.0F / extent.y);
        switch (kind) {
        case gradient_kind_code_linear:
            return across * 0.5F + 0.5F;
        case gradient_kind_code_radial:
            return length(across, up);
        case gradient_kind_code_angular:
            return x.value != 0.0F || y.value != 0.0F ? turn(x, y) + 0.5F : Dual<N>(0.5F, INFINITY);
        case gradient_kind_code_box:
            return max(abs(across), abs(up));
        }
    }
#endif
} Ramp_gradient;

typedef struct Stripe_layer {
    metal_packed_float3x2 frame;
    packed_float2 bend;
    float wavelength;
    float start;
    float radial;
#ifdef __METAL_VERSION__
    auto wrap() const -> metal_wrap_mode_code { return metal_wrap_mode_code_periodic; }

    template <int N>
    auto operator()(const Dual<N> x, const Dual<N> y) const -> Dual<N> {
        const Dual<N> travel = mix(abs(x) * bend.y + y * bend.x, length(x, y), radial);
        return travel.mapped(coordinate_remainder(travel.value, wavelength) / wavelength + metal::fract(start), 1.0F / wavelength);
    }
#endif
} Stripe_layer;

typedef struct Color_field_layer {
    float falloff;
    float grain;
    float hue;
    metal_seed_parameters seed;
} Color_field_layer;

typedef struct Grid_layer {
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    Grid_pattern_code pattern;
    float row_height;
    float brick_width;
    float offset;
    int32_t offset_frequency;
    float squash;
    int32_t squash_frequency;
    float mortar_size;
    float band;
    float color_spread;
} Grid_layer;

static_assert(sizeof(Ramp_bins) == 12U && alignof(Ramp_bins) == 4U);
static_assert(sizeof(Ramp_gradient) == 36U && alignof(Ramp_gradient) == 4U);
static_assert(sizeof(Stripe_layer) == 44U && alignof(Stripe_layer) == 4U);
static_assert(sizeof(Color_field_layer) == 24U && alignof(Color_field_layer) == 4U);
static_assert(sizeof(Grid_layer) == 76U && alignof(Grid_layer) == 4U);
static_assert(__builtin_offsetof(Ramp_gradient, kind) == 32U && __builtin_offsetof(Stripe_layer, wavelength) == 32U);
static_assert(__builtin_offsetof(Grid_layer, pattern) == 36U && __builtin_offsetof(Grid_layer, band) == 68U);

#ifdef __METAL_VERSION__
struct Color_sum {
    float4 moments;
    float weight;
    float nearest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LATTICES]

static inline auto grid_stroke(const float phase, const float pitch, const float width, const float band) -> float {
    const float duty = metal::saturate(width / pitch);
    const float span = band / pitch;
    const float local = metal::fract(phase);
    const auto integrated = [&] {
        const float remainder = metal::fract(span);
        const float start = metal::fract(local + 0.5F * duty - metal::fract(0.5F * span));
        const float end = start + remainder;
        const float residual = metal::clamp(end, start, metal::max(duty, start)) - start + metal::clamp(end - 1.0F, 0.0F, duty);
        return metal::saturate(duty + (residual - remainder * duty) / span);
    };
    return metal::isinf(span) ? duty : span > 0.0F && duty + span > 1.0F ? integrated() : field_stroke(metal::min(local, 1.0F - local) * pitch, width, band);
}

template <int N, int Sides>
struct Lattice_tile {
    int3 cell;
    metal::vec<float, Sides> pitch;
    float walled;
    metal::array<Dual<N>, Sides> gaps;
    metal::array<int3, Sides> beyond;

    auto wall() const -> Dual<N> {
        return unrolled<1, Sides>(gaps[0U], [&](const int side, const Dual<N> held) { return min(held, gaps[uint(side)]); });
    }

    template <typename At>
    auto band(const At at, const int side) const -> float {
        return metal::length(gaps[uint(side)].slope * at.pixel);
    }

    template <typename At>
    auto lined(const At at, const float width) const -> float {
        return 1.0F - unrolled<0, Sides>(1.0F, [&](const int side, const float open) {
            const float seen = band(at, side);
            const float share = metal::mix(1.0F, walled, metal::saturate(seen / pitch[side]));
            return open * (1.0F - share * grid_stroke(gaps[uint(side)].value / pitch[side], pitch[side], width, seen));
        });
    }

    template <typename At, typename Draw>
    auto drawn(const At at, const Draw draw) const -> float {
        return unrolled<0, Sides>(draw(cell), [&](const int side, const float held) {
            const float outside = field_coverage(gaps[uint(side)].value, band(at, side));
            return outside > 0.0F ? metal::mix(held, draw(beyond[uint(side)]), outside) : held;
        });
    }

    template <typename At>
    auto settled(const At at, const float level, const float mean = 0.5F, const float variance = 1.0F / 12.0F) const -> Dual<N> {
        constexpr float cell_width = 0.15F;
        return at.scaled(1.0F / pitch.xy).resolved(Dual<N>(level), {mean, variance, 0.0F, cell_width, 1.0F});
    }
};

struct Course_lattice {
    float2 pitch;
    float offset;
    float squash;
    int2 every;

    auto course(const int row) const -> float2 {
        const bool2 altered = every > 0 && row % metal::max(every, 1) == 0;
        return float2(altered.x ? offset : 0.0F, altered.y ? pitch.x * squash : pitch.x);
    }

    template <int N, bool Filtered, bool Tiled>
    auto operator()(const Place<2, N, Filtered, Tiled> at) const -> Lattice_tile<N, 2> {
        const Dual<N> up = at.at[1] * (1.0F / pitch.y);
        const auto along = [&](const int row) { return at.at[0] * (1.0F / course(row).y) + course(row).x; };
        const auto gap = [](const Dual<N> phase) { return min(phase, 1.0F - phase); };
        const auto nearer = [](const Dual<N> phase) { return phase.value <= 0.5F ? -1 : 1; };
        const int row = int(metal::floor(up.value));
        const int column = int(metal::floor(along(row).value));
        const Dual<N> x = along(row) - float(column);
        const Dual<N> y = up - float(row);
        const int next = row + nearer(y);
        const float2 size(course(row).y, pitch.y);
        return {int3(column, row, 0), size, 1.0F, {{gap(x) * size.x, gap(y) * size.y}}, {{int3(column + nearer(x), row, 0), int3(int(metal::floor(along(next).value)), next, 0)}}};
    }
};

struct Hexagon_lattice {
    float size;

    template <int N, bool Filtered, bool Tiled>
    auto operator()(const Place<2, N, Filtered, Tiled> at) const -> Lattice_tile<N, 3> {
        const auto place = at.at * (1.0F / size);
        const float2 site = place.value();
        const float2 cell = hexagon_rounded(float2(2.0F * site.x, root_three * site.y - site.x) / 3.0F);
        const Dual<N> x = (place[0] - 1.5F * cell.x) * (0.5F * root_three);
        const Dual<N> y = place[1] - root_three * (cell.y + 0.5F * cell.x);
        const auto gap = [&](const Dual<N> side) { return (0.5F * root_three - abs(side)) * size; };
        const auto beyond = [&](const Dual<N> side, const int2 step) { return int3(int2(cell) + (side.value >= 0.0F ? step : -step), 0); };
        const Dual<N> rising = x + y * 0.5F;
        const Dual<N> falling = x - y * 0.5F;
        return {
            int3(int2(cell), 0), float3(root_three * size), 2.0F / 3.0F, {{gap(y), gap(rising), gap(falling)}}, {{beyond(y, int2(0, 1)), beyond(rising, int2(1, 0)), beyond(falling, int2(1, -1))}}
        };
    }
};

struct Triangle_lattice {
    float size;

    template <int N, bool Filtered, bool Tiled>
    auto operator()(const Place<2, N, Filtered, Tiled> at) const -> Lattice_tile<N, 3> {
        const float height = 0.5F * root_three * size;
        const Dual<N> up = at.at[1] * (1.0F / height);
        const Dual<N> across = at.at[0] * (1.0F / size) - up * 0.5F;
        const float2 cell = metal::floor(float2(across.value, up.value));
        const Dual<N> x = across - cell.x;
        const Dual<N> y = up - cell.y;
        const bool flipped = x.value + y.value > 1.0F;
        const auto inner = [&](const Dual<N> phase) { return flipped ? 1.0F - phase : phase; };
        const auto beyond = [&](const int2 step) { return int3(int2(cell) + (flipped ? step : -step), int(!flipped)); };
        const Dual<N> a = inner(x);
        const Dual<N> b = inner(y);
        return {int3(int2(cell), int(flipped)), float3(height), 1.0F, {{a * height, b * height, (1.0F - a - b) * height}}, {{beyond(int2(1, 0)), beyond(int2(0, 1)), beyond(int2(0))}}};
    }
};

template <typename Tiling>
static inline auto lattice_walls(const Tiling tiling) {
    return field_of([tiling](const auto at) { return tiling(at).wall(); });
}

template <typename Tiling>
static inline auto lattice_levels(const Tiling tiling) {
    return field_of([tiling](const auto at) {
        const auto tile = tiling(at);
        return tile.settled(at, tile.drawn(at, [&](const int3 cell) { return unit_draws(cell, at.stream).x; }));
    });
}

static inline auto grid_shade(const Grid_layer parameters, const float4 line, const float4 primary, const float4 alternate, const float2 point) -> float4 {
    const auto at = placed(point, parameters.band);
    const uint seed = seeded(parameters.seed);
    const float4 ink = premultiply(line);
    const float4 base = premultiply(primary);
    const float4 variation = premultiply(alternate) - base;
    const Course_lattice courses{float2(parameters.brick_width, parameters.row_height), parameters.offset, parameters.squash, int2(parameters.offset_frequency, parameters.squash_frequency)};
    const auto shaded = [&](const auto tile, const float level) { return metal::mix(metal::fma(variation, float4(level), base), ink, tile.lined(at, parameters.mortar_size)); };
    const auto paved = [&](const auto tile, const auto draw, const float spread) { return shaded(tile, spread * tile.settled(at, tile.drawn(at, draw)).value); };
    const auto random = [&](const int3 cell) { return unit_draws(int4(cell, 0), seed).x; };
    switch (parameters.pattern) {
    case grid_pattern_code_lines:
        return ink * courses(at).lined(at, parameters.mortar_size);
    case grid_pattern_code_checker: {
        const auto alternating = [&](const float place, const float pitch) { return wave_level(metal_wave_profile_code_square, 0.5F * place / pitch, 0.5F * parameters.band / pitch); };
        const auto regular = [&] {
            const float x = alternating(point.x, parameters.brick_width);
            return shaded(courses(at), metal::mix(x, 1.0F - x, alternating(point.y, parameters.row_height)));
        };
        return metal::all(courses.every <= 0) ? regular() : paved(courses(at), [](const int3 cell) { return float((cell.x ^ cell.y) & 1); }, 1.0F);
    }
    case grid_pattern_code_brick:
        return paved(courses(at), random, parameters.color_spread);
    case grid_pattern_code_dots: {
        const auto tile = courses(at);
        const float2 beside = 0.5F * tile.pitch - float2(tile.gaps[0U].value, tile.gaps[1U].value);
        const float mean = metal::saturate(M_PI_F * parameters.mortar_size * parameters.mortar_size / (tile.pitch.x * tile.pitch.y));
        return ink * tile.settled(at, field_coverage(metal::length(beside) - parameters.mortar_size, parameters.band), mean, 0.0F).value;
    }
    case grid_pattern_code_hexagon:
        return paved(Hexagon_lattice{parameters.row_height}(at), random, parameters.color_spread);
    case grid_pattern_code_triangle:
        return paved(Triangle_lattice{parameters.row_height}(at), random, parameters.color_spread);
    }
}

// --- [COLOR_FIELDS]

template <typename Site, typename Color>
static inline auto color_field_shade(const float2 uv, const float2 aspect, const float falloff, const float hue, const float grain, const uint count, const Site site, const Color color) -> float4 {
    const auto added = [=](const uint index, const Color_sum held) {
        const float4 polar = color(index);
        const float distance = metal::length_squared((uv - site(index)) * aspect);
        const float nearest = metal::min(held.nearest, distance);
        const float2 kept = metal::fast::exp(-falloff * (float2(held.nearest, distance) - nearest));
        return Color_sum{held.moments * kept.x + kept.y * polar.w * float4(polar.x, polar.y * bearing(polar.z), 1.0F), held.weight * kept.x + kept.y, nearest};
    };
    const Color_sum sum = fold(Steps<color_field_points>(count), Color_sum{float4(0.0F), 0.0F, MAXFLOAT}, added);
    const float opacity = sum.moments.w;
    return opacity > 0.0F ? float4(metal::max(oklab_to_rgb(float3(sum.moments.x, rotation(hue) * sum.moments.yz) / opacity) + grain, 0.0F), opacity / sum.weight) : float4(0.0F);
}
#endif
