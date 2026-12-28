#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float root_three = 1.7320508F;
constexpr constant uint color_field_points = 1U << 13U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Gradient_kind_code : uint32_t {
    gradient_kind_code_linear,
    gradient_kind_code_radial,
    gradient_kind_code_angular,
    gradient_kind_code_box
} Gradient_kind_code;

typedef enum __attribute__((enum_extensibility(closed))) Grid_pattern_code : uint32_t {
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

struct Lattice_tile {
    metal::array<int3, 4> cells;
    float4 shares;
    float3 phases;
    float3 pitches;
    float3 spans;
    float walled;

    [[gnu::always_inline]] auto lined(const float width) const -> float {
        const float3 present_share = metal::mix(float3(1.0F), float3(walled), metal::saturate(spans));
        const auto open = [&](const int side) { return 1.0F - present_share[side] * shading::strip_coverage(phases[side], spans[side], width / pitches[side]); };
        return 1.0F - open(0) * open(1) * open(2);
    }

    auto visibility() const -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, metal::max3(spans.x, spans.y, spans.z)); }

    template <typename Draw>
    [[gnu::always_inline]] auto leveled(const Draw draw) const -> float {
        const float level = fold(Steps<4U>(), 0.0F, [&](const uint index, const float held) { return shares[index] > 0.0F ? held + shares[index] * draw(cells[index]) : held; });
        return metal::mix(0.5F, level, visibility());
    }
};

struct Course_lattice {
    float2 pitch;
    float offset;
    float squash;
    int2 every;

    [[gnu::always_inline]] auto operator()(const float2 point, const float band) const -> Lattice_tile {
        struct Course {
            int cell;
            int beside;
            float phase;
            float pitch;
        };

        const auto course = [](const float along, const float span) {
            const float whole = metal::floor(along);
            const float phase = along - whole;
            return Course{int(whole), int(whole) + (phase <= 0.5F ? -1 : 1), metal::min(phase, 1.0F - phase), span};
        };
        const auto bricks = [&](const int row) {
            const float2 altered = float2(every > 0 && row % metal::max(every, 1) == 0);
            const float span = pitch.x * metal::mix(1.0F, squash, altered.y);
            return course(point.x / span + altered.x * offset, span);
        };
        const Course rows = course(point.y / pitch.y, pitch.y);
        const Course here = bricks(rows.cell);
        const Course next = bricks(rows.beside);
        const float3 out = metal::saturate(0.5F - float3(here.phase, next.phase, rows.phase) * float3(here.pitch, next.pitch, rows.pitch) / band);
        const float3 pitches(here.pitch, rows.pitch, INFINITY);
        return {
            {{int3(here.cell, rows.cell, 0), int3(here.beside, rows.cell, 0), int3(next.cell, rows.beside, 0), int3(next.beside, rows.beside, 0)}},
            float4(1.0F - out.x, out.x, 1.0F - out.y, out.y) * float2(1.0F - out.z, out.z).xxyy,
            float3(here.phase, rows.phase, 0.5F),
            pitches,
            band / pitches,
            1.0F
        };
    }
};

struct Polygon_lattice {
    float size;
    bool triangular;

    [[gnu::always_inline]] auto tile(const metal::array<int3, 4> cells, const float3 phases, const float span, const float walled) const -> Lattice_tile {
        const float3 out = metal::saturate(0.5F - phases / span);
        const float3 kept = 1.0F - out;
        const float pitch = root_three * size * (triangular ? 0.5F : 1.0F);
        return {cells, float4(kept.x * kept.y * kept.z, out.x * kept.y * kept.z, out.y * kept.z, out.z), phases, float3(pitch), float3(span), walled};
    }

    [[gnu::always_inline]] auto hexagons(const float2 point, const float band) const -> Lattice_tile {
        const float2 site = point / size;
        const float2 cell = hexagon_rounded(float2(2.0F * site.x, root_three * site.y - site.x) / 3.0F);
        const float2 local(0.5F * root_three * (site.x - 1.5F * cell.x), site.y - root_three * (cell.y + 0.5F * cell.x));
        const float3 sides(local.y, local.x + 0.5F * local.y, local.x - 0.5F * local.y);
        const int3 toward = metal::select(int3(-1), int3(1), sides >= 0.0F);
        const int2 at = int2(cell);
        return tile({{int3(at, 0), int3(at + int2(0, toward.x), 0), int3(at + int2(toward.y, 0), 0), int3(at + int2(toward.z, -toward.z), 0)}},
            0.5F - metal::abs(sides) / root_three,
            band / (root_three * size),
            2.0F / 3.0F);
    }

    [[gnu::always_inline]] auto triangles(const float2 point, const float band) const -> Lattice_tile {
        const float height = 0.5F * root_three * size;
        const float2 skewed(point.x / size - 0.5F * point.y / height, point.y / height);
        const float2 cell = metal::floor(skewed);
        const float2 local = skewed - cell;
        const bool flipped = local.x + local.y > 1.0F;
        const float2 near = flipped ? 1.0F - local : local;
        const int toward = flipped ? 1 : -1;
        const int2 at = int2(cell);
        return tile({{int3(at, int(flipped)), int3(at + int2(toward, 0), int(!flipped)), int3(at + int2(0, toward), int(!flipped)), int3(at, int(!flipped))}},
            float3(near, 1.0F - near.x - near.y),
            band / height,
            1.0F);
    }

    [[gnu::always_inline]] auto operator()(const float2 point, const float band) const -> Lattice_tile { return triangular ? triangles(point, band) : hexagons(point, band); }
};

[[gnu::always_inline]] static inline auto grid_shade(const Grid_layer layer, const float4 line, const float4 primary, const float4 alternate, const float2 point) -> float4 {
    const Course_lattice courses{float2(layer.brick_width, layer.row_height), layer.offset, layer.squash, int2(layer.offset_frequency, layer.squash_frequency)};
    const bool triangular = layer.pattern == grid_pattern_code_triangle;
    const Lattice_tile tile = triangular || layer.pattern == grid_pattern_code_hexagon ? Polygon_lattice{layer.row_height, triangular}(point, layer.band) : courses(point, layer.band);
    const float4 ink = premultiply(line);
    const auto paved = [&](const float level) { return metal::mix(metal::mix(premultiply(primary), premultiply(alternate), level), ink, tile.lined(layer.mortar_size)); };
    switch (layer.pattern) {
    case grid_pattern_code_lines:
        return ink * tile.lined(layer.mortar_size);
    case grid_pattern_code_dots: {
        const float2 pitch = tile.pitches.xy;
        const float mean = disc_coverage(2.0F * layer.mortar_size / pitch.x, pitch.y / pitch.x);
        const float distance = metal::length((0.5F - tile.phases.xy) * pitch);
        return ink * metal::mix(mean, shape_coverage(distance - layer.mortar_size, layer.band), tile.visibility());
    }
    case grid_pattern_code_checker:
        return paved(tile.leveled([](const int3 cell) { return float((cell.x ^ cell.y) & 1); }));
    case grid_pattern_code_brick:
    case grid_pattern_code_hexagon:
    case grid_pattern_code_triangle:
        return paved(layer.color_spread * tile.leveled([seed = seeded(layer.seed)](const int3 cell) { return unit_draws(int4(cell, 0), seed).x; }));
    }
}

// --- [COLOR_FIELDS]

template <bool Clip = true, typename Site, typename Color>
static inline auto color_field_shade(const float2 uv, const float2 aspect, const float falloff, const float hue, const float grain, const uint count, const Site site, const Color lab) -> float4 {
    const auto added = [=](const uint index, const Color_sum held) {
        const float distance = metal::length_squared((uv - site(index)) * aspect);
        const float nearest = metal::min(held.nearest, distance);
        const float2 kept = metal::fast::exp(-falloff * (float2(held.nearest, distance) - nearest));
        return Color_sum{held.moments * kept.x + premultiply(lab(index), kept.y), held.weight * kept.x + kept.y, nearest};
    };
    const Color_sum sum = fold(Steps<color_field_points>(count), Color_sum{float4(0.0F), 0.0F, MAXFLOAT}, added);
    const float opacity = sum.moments.w;
    const auto mixed = [&] {
        const float3 rgb = oklab_to_rgb(float3(sum.moments.x, rotation(hue) * sum.moments.yz) / opacity) + grain;
        return float4(Clip ? metal::max(rgb, 0.0F) : rgb, opacity / sum.weight);
    };
    return opacity > 0.0F ? mixed() : float4(0.0F);
}
#endif
