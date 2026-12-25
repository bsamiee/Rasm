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
            return x.value != 0.0F || y.value != 0.0F ? length(across, up) : up;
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
        const Dual<N> straight = abs(x) * bend.y + y * bend.x;
        const Dual<N> travel = mix(straight, x.value != 0.0F || y.value != 0.0F ? length(x, y) : straight, radial);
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

template <typename At, int N>
static inline auto pixel_width(const At at, const Dual<N> level) -> float {
    return metal::length(level.slope * at.pixel);
}

template <typename At, int N>
static inline auto share_beyond(const At at, const Dual<N> gap) -> float {
    return field_coverage(gap.value, pixel_width(at, gap));
}

template <int N, int Sides>
struct Lattice_tile {
    metal::array<int3, 4> cells;
    float4 shares;
    metal::array<Dual<N>, Sides> gaps;
    metal::vec<float, Sides> pitches;
    float walled;

    auto wall() const -> Dual<N> {
        return unrolled<1, Sides>(gaps[0U], [&](const int side, const Dual<N> held) { return min(held, gaps[uint(side)]); });
    }

    template <typename At>
    auto lined(const At at, const float width) const -> float {
        return 1.0F - unrolled<0, Sides>(1.0F, [&](const int side, const float open) {
            const float band = pixel_width(at, gaps[uint(side)]);
            const float share = metal::mix(1.0F, walled, metal::saturate(band / pitches[side]));
            return open * (1.0F - share * grid_stroke(gaps[uint(side)].value / pitches[side], pitches[side], width, band));
        });
    }

    template <typename Draw>
    auto drawn(const Draw draw) const -> float {
        return unrolled<0, 4>(0.0F, [&](const int index, const float held) { return shares[index] > 0.0F ? held + shares[index] * draw(cells[uint(index)]) : held; });
    }

    template <typename At>
    auto visibility(const At at) const -> float {
        constexpr float2 fade(0.5F, 1.0F);
        const float widest = unrolled<0, Sides>(0.0F, [&](const int side, const float held) { return metal::max(held, pixel_width(at, gaps[uint(side)]) / pitches[side]); });
        return 1.0F - metal::smoothstep(fade.x, fade.y, widest);
    }
};

struct Course_lattice {
    float2 pitch;
    float offset;
    float squash;
    int2 every;

    template <int N, bool Filtered, bool Tiled>
    auto operator()(const Place<2, N, Filtered, Tiled> at) const -> Lattice_tile<N, 2> {
        struct Course {
            int3 cell;
            int3 beside;
            Dual<N> gap;
            float span;
        };

        const auto nearer = [](const Dual<N> phase) { return phase.value <= 0.5F ? -1 : 1; };
        const auto gap_of = [](const Dual<N> phase, const float span) { return min(phase, 1.0F - phase) * span; };
        const auto course = [&](const int row) {
            const bool2 altered = every > 0 && row % metal::max(every, 1) == 0;
            const float span = altered.y ? pitch.x * squash : pitch.x;
            const Dual<N> along = at.at[0] * (1.0F / span) + (altered.x ? offset : 0.0F);
            const int column = int(metal::floor(along.value));
            const Dual<N> phase = along - float(column);
            return Course{int3(column, row, 0), int3(column + nearer(phase), row, 0), gap_of(phase, span), span};
        };
        const Dual<N> down = at.at[1] * (1.0F / pitch.y);
        const int row = int(metal::floor(down.value));
        const Dual<N> phase = down - float(row);
        const Dual<N> gap = gap_of(phase, pitch.y);
        const Course here = course(row);
        const Course next = course(row + nearer(phase));
        const float2 beside(share_beyond(at, here.gap), share_beyond(at, next.gap));
        const float below = share_beyond(at, gap);
        const float4 shares = float4(1.0F - beside.x, beside.x, 1.0F - beside.y, beside.y) * float4(float2(1.0F - below), float2(below));
        return {{{here.cell, here.beside, next.cell, next.beside}}, shares, {{here.gap, gap}}, float2(here.span, pitch.y), 1.0F};
    }
};

template <typename At, int N>
static inline auto polygon_tile(const At at, const metal::array<int3, 4> cells, const metal::array<Dual<N>, 3> gaps, const float pitch, const float walled) -> Lattice_tile<N, 3> {
    const float3 out(share_beyond(at, gaps[0U]), share_beyond(at, gaps[1U]), share_beyond(at, gaps[2U]));
    const float3 kept = 1.0F - out;
    return {cells, float4(kept.x * kept.y * kept.z, out.x * kept.y * kept.z, out.y * kept.z, out.z), gaps, float3(pitch), walled};
}

struct Hexagon_lattice {
    float size;

    template <int N, bool Filtered, bool Tiled>
    auto operator()(const Place<2, N, Filtered, Tiled> at) const -> Lattice_tile<N, 3> {
        const auto place = at.at * (1.0F / size);
        const float2 site = place.value();
        const float2 cell = hexagon_rounded(float2(2.0F * site.x, root_three * site.y - site.x) / 3.0F);
        const Dual<N> x = (place[0] - 1.5F * cell.x) * (0.5F * root_three);
        const Dual<N> y = place[1] - root_three * (cell.y + 0.5F * cell.x);
        const Dual<N> rising = x + y * 0.5F;
        const Dual<N> falling = x - y * 0.5F;
        const auto gap = [&](const Dual<N> side) { return (0.5F * root_three - abs(side)) * size; };
        const auto beyond = [&](const Dual<N> side, const int2 step) { return int3(int2(cell) + (side.value >= 0.0F ? step : -step), 0); };
        const metal::array<int3, 4> cells{{int3(int2(cell), 0), beyond(y, int2(0, 1)), beyond(rising, int2(1, 0)), beyond(falling, int2(1, -1))}};
        return polygon_tile(at, cells, metal::array<Dual<N>, 3>{{gap(y), gap(rising), gap(falling)}}, root_three * size, 2.0F / 3.0F);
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
        const Dual<N> a = flipped ? 1.0F - x : x;
        const Dual<N> b = flipped ? 1.0F - y : y;
        const auto beyond = [&](const int2 step) { return int3(int2(cell) + (flipped ? step : -step), int(!flipped)); };
        const metal::array<int3, 4> cells{{int3(int2(cell), int(flipped)), beyond(int2(1, 0)), beyond(int2(0, 1)), beyond(int2(0))}};
        return polygon_tile(at, cells, metal::array<Dual<N>, 3>{{a * height, b * height, (1.0F - a - b) * height}}, height, 1.0F);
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
        const float seen = tile.visibility(at);
        const float level = tile.drawn([&](const int3 cell) { return unit_draws(cell, at.stream).x; });
        return decltype(tile.wall())(metal::mix(0.5F, level, seen), 0.0F, 0.0F * at.at[0].curvature, (1.0F - seen * seen) / 12.0F);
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
    const auto paved = [&](const auto tile, const auto draw, const float spread) { return shaded(tile, spread * metal::mix(0.5F, tile.drawn(draw), tile.visibility(at))); };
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
        const float2 beside = 0.5F * tile.pitches - float2(tile.gaps[0U].value, tile.gaps[1U].value);
        const float mean = metal::saturate(M_PI_F * parameters.mortar_size * parameters.mortar_size / (tile.pitches.x * tile.pitches.y));
        return ink * metal::mix(mean, field_coverage(metal::length(beside) - parameters.mortar_size, parameters.band), tile.visibility(at));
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
