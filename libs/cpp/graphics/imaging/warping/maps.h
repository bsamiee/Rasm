#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_maps = 32, warp_most_rows = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Warp_map_code : uint32_t {
    warp_map_code_homography,
    warp_map_code_lens,
    warp_map_code_picture,
    warp_map_code_polar,
    warp_map_code_waves,
    warp_map_code_ripples,
    warp_map_code_turbulence,
    warp_map_code_poles,
    warp_map_code_strokes,
    warp_map_code_edges
} Warp_map_code;

typedef enum __attribute__((enum_extensibility(closed))) Warp_reading : uint32_t {
    warp_reading_places MEANING("Places in the source as shares of its width and height, with coverage in the fourth lane"),
    warp_reading_offsets MEANING("Ways to move, in short sides of the source"),
    warp_reading_slopes MEANING("Rise of the height in the third lane, over a short side of the source"),
    warp_reading_lattice MEANING("Control points from corner to corner, each the place in the source it shows, as shares")
} Warp_reading;

typedef enum __attribute__((enum_extensibility(closed))) Warp_unrolling : uint32_t {
    warp_unrolling_none,
    warp_unrolling_disc MEANING("Winds a strip into a disc"),
    warp_unrolling_strip MEANING("Unrolls a disc into a strip")
} Warp_unrolling;

typedef struct Warp_map {
    metal_varying_parameters share MEANING("Strength, 1 for the whole move and below 0 the other way");
    Warp_map_code kind;
    uint32_t reserved;
} Warp_map;

typedef struct Warp_homography {
    Warp_map map;
    metal_packed_float4x4 matrix MEANING("Takes a pixel of the result to the source, for row vectors");
} Warp_homography;

typedef struct Warp_lens {
    Warp_map map;
    metal_projection_parameters output MEANING("Lens the result is seen through");
    metal_projection_parameters input MEANING("Lens the source was taken with");
    metal_packed_quaternion turn MEANING("Takes a direction of the result to the source");
} Warp_lens;

typedef struct Warp_picture {
    Warp_map map;
    metal_table_texture plane;
    metal_packed_float4x4 gain MEANING("Takes the lanes read to the way right, the way down, the frames back and the coverage, for row vectors. Places meet it with 1 in the fourth lane");
    Warp_reading reading;
    metal_sampling_code sampling;
    int32_t reach MEANING("Lobes of the Lanczos filter");
    float carried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the first two lanes that a slope adds to itself as offsets");
} Warp_picture;

typedef struct Warp_polar {
    Warp_map map;
    packed_float2 center MEANING("Middle, as shares of the width and height");
    packed_float2 held MEANING("Shares of right and down that turn and swell leave alone");
    float radius PARAMETER(parameter_unit_short_side, 0.0F, 100.0F, "Short sides from the middle at which turn and swell end, 0 for neither") USUAL(0.05F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Turn at the middle") USUAL(-6.2831853F, 6.2831853F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, 100.0F, "How far out the turn holds before it dies away, 0 for the same turn up to the radius") USUAL(0.0F, 4.0F);
    int32_t arms PARAMETER(parameter_unit_one, 0, 1000, "Arms the turn is gathered into, 0 for none");
    float arm_angle PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Direction of the first arm");
    float swell PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Swelling of the middle above 0, pinching below");
    uint32_t mirrors PARAMETER(parameter_unit_one, 0, 1000, "Mirror lines through the middle, 0 for none") USUAL(0, 24);
    float mirror_angle PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Direction of the first mirror line");
    float zoom PARAMETER(parameter_unit_one, -24.0F, 24.0F, "Doublings of size about the middle") USUAL(-3.0F, 3.0F);
    float power PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Added to the power of the distance from the middle, and to how often the picture goes around it") USUAL(-1.0F, 3.0F);
    float spiral PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Radians wound for each factor e of distance. The halvings below times 0.1103 join each copy to the next");
    float repeat PARAMETER(parameter_unit_one, 0.0F, 24.0F, "Halvings from the picture to the copy of itself within it, 0 for none") USUAL(0.0F, 6.0F);
    Warp_unrolling unrolling;
    uint32_t reserved;
} Warp_polar;

typedef struct Warp_waves {
    Warp_map map;
    packed_float2 center MEANING("Middle, as shares of the width and height");
    packed_float2 wavelength MEANING("Least and greatest length of a wave in short sides");
    packed_float2 amplitude MEANING("Least and greatest height of a wave");
    packed_float2 amount MEANING("Short sides a wave of height 1 moves the picture, right and down");
    float direction PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Direction in which bands follow one another");
    float spread PARAMETER(parameter_unit_radian, 0.0F, 6.2831853F, "Angle over which the directions of the waves fan out");
    float phase PARAMETER(parameter_unit_one, -1.0e+6F, 1.0e+6F, "Wavelengths passed");
    float decay PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Rate at which waves die away over a short side from the middle") USUAL(0.0F, 8.0F);
    float turn PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Turn of the motion of a ring away from its spokes");
    float radius PARAMETER(parameter_unit_short_side, 0.0F, 100.0F, "Short sides at which rings end, 0 for bands");
    metal_wave_profile_code profile;
    uint32_t count PARAMETER(parameter_unit_one, 0, warp_most_rows, "Waves added together") USUAL(1, 12);
    metal_seed_parameters seed;
    uint32_t reserved;
} Warp_waves;

typedef struct Warp_turbulence {
    Warp_map map;
    metal_noise_source_parameters source;
    packed_float2 amount MEANING("Farthest the noise moves a point, in short sides right and down");
    metal_seed_parameters seed;
    uint32_t reserved;
} Warp_turbulence;

typedef struct Warp_edges {
    Warp_map map;
    float band PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the height each edge takes");
    float curl PARAMETER(parameter_unit_short_side, -10.0F, 10.0F, "Short sides both edges roll toward the middle");
    float pinch PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which the edges narrow");
    uint32_t reserved;
} Warp_edges;

// --- [ROWS]

typedef struct Warp_rows {
    Warp_map map;
    uint32_t count PARAMETER(parameter_unit_one, 0, warp_most_rows, "Ripples, poles or strokes that follow the record");
    uint32_t reserved;
} Warp_rows;

typedef struct Warp_ripple {
    packed_float2 center MEANING("Place of the touch, as shares of the width and height");
    float age PARAMETER(parameter_unit_second, 0.0F, 1.0e+6F, "Time since the touch");
    float amplitude PARAMETER(parameter_unit_short_side, -1.0F, 1.0F, "Short sides a crest pushes the picture outward");
    float frequency PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Radians of the wave over a short side");
    float speed PARAMETER(parameter_unit_per_second, 0.0F, 1.0e+5F, "Short sides the front travels in a second");
    float decay PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Rate at which the wave dies away over a short side behind its front");
    float light PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light on a crest, for a caller that shades one");
} Warp_ripple;

typedef struct Warp_pole {
    packed_float2 center MEANING("Place, as shares of the width and height");
    float strength MEANING("Pull at one core radius in short sides, below 0 a push");
    float circulation MEANING("Turn around the pole at one core radius in short sides");
    float exponent PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Power of distance by which both fall, 1 as around a line and 2 as around a charge");
    float core MEANING("Radius in short sides within which both level off");
} Warp_pole;

typedef struct Warp_stroke {
    packed_float2 center MEANING("Middle of the brush, as shares of the width and height");
    packed_float2 travel MEANING("Way the brush moved while it pressed, in short sides");
    float radius PARAMETER(parameter_unit_short_side, 0.0F, 100.0F, "Radius of the brush in short sides") USUAL(0.01F, 0.5F);
    float pressure PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Doublings by which the middle shrinks above 0 and grows below") USUAL(-1.0F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Turn of the middle");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 100.0F, "How early the brush softens toward its rim, 0 for a hard one") USUAL(1.0F, 4.0F);
    float restored PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the strokes before it that the brush undoes");
    uint32_t reserved;
} Warp_stroke;

static_assert(sizeof(Warp_map) == 24U && alignof(Warp_map) == 8U);
static_assert(sizeof(Warp_homography) == 88U && sizeof(Warp_lens) == 216U && sizeof(Warp_picture) == 112U && sizeof(Warp_polar) == 96U);
static_assert(sizeof(Warp_waves) == 104U && sizeof(Warp_turbulence) == 176U && sizeof(Warp_edges) == 40U && sizeof(Warp_rows) == 32U);
static_assert(sizeof(Warp_ripple) == 32U && sizeof(Warp_pole) == 24U && sizeof(Warp_stroke) == 40U);
static_assert(__builtin_offsetof(Warp_picture, plane) == 24U && __builtin_offsetof(Warp_picture, reading) == 96U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

// --- [REACH]

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline float warp_brushed_reach(const float radius, const float pressure, const float turn) {
    const float grown = __builtin_fabsf(1.0F - __builtin_exp2f(pressure));
    const float turned = __builtin_fabsf(turn);
    return radius * (grown + (turned < 2.0F ? turned : 2.0F));
}

static inline packed_float3 warp_corner_reach(const metal_packed_float4x4 matrix, const float x, const float y) {
    const float depth = x * matrix.rows[0].w + y * matrix.rows[1].w + matrix.rows[3].w;
    const packed_float3 reach = {
        __builtin_fabsf(x * matrix.rows[0].x + y * matrix.rows[1].x + matrix.rows[3].x - depth * x), __builtin_fabsf(x * matrix.rows[0].y + y * matrix.rows[1].y + matrix.rows[3].y - depth * y), depth
    };
    return reach;
}

static inline packed_float2 warp_homography_reach(const metal_packed_float4x4 matrix, const packed_float2 extent) {
    const packed_float3 first = warp_corner_reach(matrix, 0.0F, 0.0F);
    const packed_float3 second = warp_corner_reach(matrix, extent.x, 0.0F);
    const packed_float3 third = warp_corner_reach(matrix, extent.x, extent.y);
    const packed_float3 fourth = warp_corner_reach(matrix, 0.0F, extent.y);
    const float nearest = __builtin_fminf(__builtin_fminf(first.z, second.z), __builtin_fminf(third.z, fourth.z));
    const float across = __builtin_fmaxf(__builtin_fmaxf(first.x, second.x), __builtin_fmaxf(third.x, fourth.x));
    const float down = __builtin_fmaxf(__builtin_fmaxf(first.y, second.y), __builtin_fmaxf(third.y, fourth.y));
    const float leaning = 0.25F * (__builtin_fabsf(matrix.rows[0].w) * extent.x + __builtin_fabsf(matrix.rows[1].w) * extent.y);
    const packed_float2 bound = {(across + leaning * extent.x) / nearest, (down + leaning * extent.y) / nearest};
    return nearest > 0.0F ? bound : extent;
}

static inline packed_float2 warp_row_reach(const Warp_map_code kind, const void* _Nonnull const rows, const uint32_t index) {
    switch (kind) {
    case warp_map_code_ripples: {
        const float around = __builtin_fabsf(((const Warp_ripple*)rows + index)->amplitude);
        const packed_float2 reach = {around, around};
        return reach;
    }
    case warp_map_code_poles: {
        const Warp_pole* const pole = (const Warp_pole*)rows + index;
        const float around = __builtin_hypotf(pole->strength, pole->circulation);
        const packed_float2 reach = {around, around};
        return reach;
    }
    case warp_map_code_strokes: {
        const Warp_stroke* const stroke = (const Warp_stroke*)rows + index;
        const float around = warp_brushed_reach(stroke->radius, stroke->pressure, stroke->turn);
        const packed_float2 reach = {around + __builtin_fabsf(stroke->travel.x), around + __builtin_fabsf(stroke->travel.y)};
        return reach;
    }
    case warp_map_code_homography:
    case warp_map_code_lens:
    case warp_map_code_picture:
    case warp_map_code_polar:
    case warp_map_code_waves:
    case warp_map_code_turbulence:
    case warp_map_code_edges: {
        const packed_float2 none = {0.0F, 0.0F};
        return none;
    }
    }
}

static inline packed_float2 warp_rows_reach(const Warp_map_code kind, const void* _Nonnull const rows, const uint32_t count) {
    const packed_float2 none = {0.0F, 0.0F};
    const packed_float2 last = count > 0U ? warp_row_reach(kind, rows, count - 1U) : none;
    const packed_float2 before = count > 1U ? warp_rows_reach(kind, rows, count - 1U) : none;
    const packed_float2 sum = {before.x + last.x, before.y + last.y};
    return sum;
}

static inline float warp_polar_reach(const Warp_polar polar) {
    const bool whole = polar.mirrors > 0U || polar.zoom != 0.0F || polar.power != 0.0F || polar.spiral != 0.0F || polar.repeat > 0.0F || polar.unrolling != warp_unrolling_none;
    const float turned = __builtin_fabsf(polar.turn);
    return whole ? INFINITY : polar.radius * ((turned < 2.0F ? turned : 2.0F) + __builtin_fabsf(polar.swell));
}

static inline packed_float2 warp_waves_reach(const Warp_waves waves) {
    const float height = __builtin_fmaxf(__builtin_fabsf(waves.amplitude.x), __builtin_fabsf(waves.amplitude.y));
    const float rings = waves.radius > 0.0F ? __builtin_hypotf(waves.amount.x, waves.amount.y) : 0.0F;
    const packed_float2 reach = {height * __builtin_fmaxf(rings, __builtin_fabsf(waves.amount.x)), height * __builtin_fmaxf(rings, __builtin_fabsf(waves.amount.y))};
    return reach;
}

static inline packed_float2 warp_moved_reach(const Warp_map* _Nonnull const map, const void* _Nullable const rows, const packed_float2 extent) {
    const float side = __builtin_fminf(extent.x, extent.y);
    switch (map->kind) {
    case warp_map_code_homography:
        return warp_homography_reach(((const Warp_homography*)map)->matrix, extent);
    case warp_map_code_lens:
    case warp_map_code_picture:
        return extent;
    case warp_map_code_polar: {
        const float around = side * warp_polar_reach(*(const Warp_polar*)map);
        const packed_float2 reach = {around, around};
        return reach;
    }
    case warp_map_code_waves: {
        const packed_float2 sides = warp_waves_reach(*(const Warp_waves*)map);
        const packed_float2 reach = {side * sides.x, side * sides.y};
        return reach;
    }
    case warp_map_code_turbulence: {
        const packed_float2 amount = ((const Warp_turbulence*)map)->amount;
        const packed_float2 reach = {side * __builtin_fabsf(amount.x), side * __builtin_fabsf(amount.y)};
        return reach;
    }
    case warp_map_code_ripples:
    case warp_map_code_poles:
    case warp_map_code_strokes: {
        const uint32_t stated = ((const Warp_rows*)map)->count;
        const uint32_t count = stated < warp_most_rows ? stated : warp_most_rows;
        const packed_float2 none = {0.0F, 0.0F};
        const packed_float2 sides = rows != nullptr ? warp_rows_reach(map->kind, rows, count) : none;
        const packed_float2 reach = {side * sides.x, side * sides.y};
        return reach;
    }
    case warp_map_code_edges: {
        const Warp_edges edges = *(const Warp_edges*)map;
        const packed_float2 reach = {0.5F * __builtin_fabsf(edges.pinch) * extent.x, side * __builtin_fabsf(edges.curl)};
        return reach;
    }
    }
}

static inline packed_float2 warp_map_reach(const Warp_map* _Nonnull const map, const void* _Nullable const rows, const packed_float2 extent) {
    const float share = __builtin_fmaxf(__builtin_fabsf(map->share.value), __builtin_fabsf(map->share.value * map->share.least));
    const packed_float2 moved = warp_moved_reach(map, rows, extent);
    const packed_float2 reach = {share > 0.0F ? __builtin_fminf(share * moved.x, extent.x) : 0.0F, share > 0.0F ? __builtin_fminf(share * moved.y, extent.y) : 0.0F};
    return reach;
}

#pragma clang diagnostic pop

#else

// --- [PLACES]

struct Warp_point {
    float2 at;
    float coverage;
    float delay;
};

struct Table_planes {
    auto operator()(const device uchar* const record) const -> metal_table_texture { return parameters_of<Warp_picture>(record).plane; }
};

static inline auto nearest_way(const float2 way, const float2 period) -> float2 { return metal::select(way, way - period * metal::rint(way / metal::max(period, FLT_MIN)), period > 0.0F); }

static inline auto shared_move(const float2 still, const Warp_point moved, const float share, const float2 period) -> Warp_point {
    const bool seen = moved.coverage > 0.0F && present(float3(moved.at, moved.delay));
    const float2 partial = metal::fma(float2(share), nearest_way(moved.at - still, period), still);
    return {!seen ? still : share == 1.0F ? moved.at : partial, metal::mix(1.0F, seen ? moved.coverage : 0.0F, metal::min(metal::abs(share), 1.0F)), seen ? share * moved.delay : 0.0F};
}

// --- [PROJECTIVE_MAPS]

static inline auto warp_moved(const Warp_homography plane, const float2 at) -> Warp_point {
    const float4 moved = transform(plane.matrix) * float4(at, 0.0F, 1.0F);
    return {moved.xy / moved.w, float(moved.w > 0.0F), 0.0F};
}

[[gnu::always_inline]] static inline auto warp_moved(const Warp_lens lens, const float2 at, const float2 extent) -> Warp_point {
    const float2 seen = reprojected(lens.output, window_of(lens.output), lens.input, window_of(lens.input), lens.turn, at * extent_of(lens.output) / extent);
    return {seen * extent / extent_of(lens.input), float(present(seen)), 0.0F};
}

// --- [PICTURED_MAPS]

template <typename Plane>
struct Warp_lattice {
    Plane points;
    metal::float4x4 gain;
    float2 last;

    auto get_width() const -> uint { return points.get_width(); }

    auto get_height() const -> uint { return points.get_height(); }

    auto read(const uint2 at) const -> float4 { return gain * float4(float4(points.read(at)).xyz, 1.0F) - float4(float2(at) / last, 0.0F, 0.0F); }
};

template <typename Height>
[[gnu::always_inline]] static inline auto rise_per_texel(const Height height, const float2 point, const float step) -> float2 {
    const float2 diagonal(1.0F, -1.0F);
    const float2 straight = 2.0F * central_difference(height, point, step);
    const float2 slanted = height(point + step) - height(point - step) + diagonal * (height(point + step * diagonal) - height(point - step * diagonal));
    return (straight + slanted) / (8.0F * step);
}

struct Warp_relief {
    float4 level;
    float2 slope;
};

template <typename Plane>
static inline auto spline_relief(const Plane plane, const float2 point) -> Warp_relief {
    const float2 grid = point - 0.5F;
    const float2 nearest = metal::rint(grid);
    const float2 past = grid - nearest;
    const auto weights = [](const float at) { return float3(0.5F * (0.5F - at) * (0.5F - at), 0.75F - at * at, 0.5F * (0.5F + at) * (0.5F + at)); };
    const auto rates = [](const float at) { return float3(at - 0.5F, -2.0F * at, at + 0.5F); };
    const metal::float2x3 level(weights(past.x), weights(past.y));
    const metal::float2x3 rate(rates(past.x), rates(past.y));
    return fold(Steps<9U>(), Warp_relief{float4(0.0F), float2(0.0F)}, [&](const uint index, const Warp_relief held) {
        const uint2 tap(index % 3U, index / 3U);
        const float4 read = texel(plane, int2(nearest) + int2(tap) - 1, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
        return Warp_relief{held.level + level[0][tap.x] * level[1][tap.y] * read, held.slope + read.z * float2(rate[0][tap.x] * level[1][tap.y], level[0][tap.x] * rate[1][tap.y])};
    });
}

template <typename Plane>
[[gnu::always_inline]] static inline auto warp_moved(const Warp_picture picture, const Plane plane, const float2 at, const float2 extent, const float2 period) -> Warp_point {
    const metal::float4x4 gain = transform(picture.gain);
    const float2 share = at / extent;
    const float2 size = float2(texture_extent(plane));
    const float side = metal::min(extent.x, extent.y);
    const auto offset = [&](const float4 way) { return Warp_point{at + side * way.xy, metal::saturate(way.w), way.z}; };
    const auto filtered = [&] { return sampled(plane, share * size, {picture.sampling, picture.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp}); };
    const auto sloped = [&] {
        const Warp_relief relief = spline_relief(plane, share * size);
        return offset(gain * float4(relief.slope * size * side / extent, relief.level.zw) + float4(picture.carried * relief.level.xy, 0.0F, 0.0F));
    };
    const auto placed = [&] {
        const float2 turn(period > 0.0F);
        const auto place = [&](const float4 stored) { return gain * float4(stored.xyz, 1.0F); };
        const float2 near = place(texel(plane, int2(metal::floor(share * size)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp)).xy;
        const float2 reference = metal::select(float2(0.0F), near, present(near));
        const auto weighed = [&](const float4 stored) -> float4 {
            const float4 seen = place(stored);
            return stored.w > 0.0F && present(seen) ? stored.w * float4(reference + nearest_way(seen.xy - reference, turn), seen.z, 1.0F) : float4(0.0F);
        };
        const float4 sum = bilinear(plane, share * size, weighed);
        return Warp_point{safe_div(sum.xy, float2(sum.w)) * extent, metal::saturate(sum.w), safe_div(sum.z, sum.w)};
    };
    const auto bent = [&] {
        const Warp_lattice<Plane> lattice{plane, gain, metal::max(size, 2.0F) - 1.0F};
        const float4 shift = sampled(lattice, share * lattice.last + 0.5F, {metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp});
        return Warp_point{(share + shift.xy) * extent, metal::saturate(shift.w), shift.z};
    };
    const auto read = [&]() -> Warp_point {
        switch (picture.reading) {
        case warp_reading_places:
            return placed();
        case warp_reading_offsets:
            return offset(gain * filtered());
        case warp_reading_slopes:
            return sloped();
        case warp_reading_lattice:
            return bent();
        }
    };
    return metal::all(size > 0.0F) ? read() : Warp_point{at, 1.0F, 0.0F};
}

// --- [CENTERED_MAPS]

static inline auto warp_shaped(const Warp_polar polar, const float2 start) -> float2 {
    const auto angle_of = [](const float2 offset) { return metal::precise::atan2(-offset.y, offset.x); };
    const auto toward = [](const float angle) { return bearing(-angle); };
    const auto mirrored = [&](const float2 offset) {
        const float period = math_tau / float(polar.mirrors);
        const float axis = coordinate_remainder(polar.mirror_angle, math_tau) + 0.5F * period;
        const float phase = metal::abs(coordinate_remainder(angle_of(offset) - axis, period));
        return toward(axis - metal::min(phase, period - phase)) * metal::length(offset);
    };
    const auto wound = [&](const float2 offset) {
        const float outer = polar.radius > 0.0F ? polar.radius : 0.5F;
        const float distance = metal::log(metal::length(offset) / outer);
        const float angle = angle_of(offset);
        const float grown = (1.0F + polar.power) * distance - polar.spiral * angle;
        const float period = polar.repeat * M_LN2_F;
        const float nested = period > 0.0F ? grown - period * metal::ceil(grown / period) : grown;
        return outer * metal::exp(nested) * toward((1.0F + polar.power) * angle + polar.spiral * distance);
    };
    const auto turned = [&](const float2 offset) {
        const float2 along = offset * (1.0F - float2(polar.held));
        const float reach = polar.radius > 0.0F ? metal::length(along) / polar.radius : 1.0F;
        const auto bent = [&] {
            const float falloff = polar.falloff > 0.0F ? metal::smoothstep(0.0F, 1.0F, 1.0F - metal::powr(reach, 1.0F / polar.falloff)) : 1.0F;
            const float arms = polar.arms <= 0 ? 1.0F : 0.5F + 0.5F * metal::cos(float(polar.arms) * (angle_of(offset) - polar.arm_angle));
            const float level = polar.swell >= 0.0F ? metal::mix(reach, M_2_PI_F * metal::asin(reach), polar.swell) : metal::mix(reach, metal::sinpi(0.5F * reach), -polar.swell);
            return offset - along + rotation(polar.turn * falloff * arms) * along * (level / reach);
        };
        return reach > 0.0F && reach < 1.0F ? bent() : offset;
    };
    const float2 sized = start * metal::exp2(-polar.zoom);
    const float2 folded = polar.mirrors > 0U ? mirrored(sized) : sized;
    const bool winds = polar.power != 0.0F || polar.spiral != 0.0F || polar.repeat > 0.0F;
    return turned(winds && metal::any(folded != 0.0F) ? wound(folded) : folded);
}

static inline auto warp_moved(const Warp_polar polar, const float2 at, const float2 extent) -> Warp_point {
    const float side = metal::min(extent.x, extent.y);
    const float2 center = float2(polar.center) * extent;
    const auto rolled = [&] {
        const float phase = 2.0F * coordinate_remainder(at.x, extent.x) / extent.x;
        return float2(metal::sinpi(phase), -metal::cospi(phase)) * at.y / (2.0F * extent.y);
    };
    const float2 offset = warp_shaped(polar, polar.unrolling == warp_unrolling_strip ? rolled() : (at - center) / side);
    const auto unrolled = [&] {
        const float angle = metal::any(offset != 0.0F) ? metal::precise::atan2(-offset.x, offset.y) : 0.0F;
        return float2(0.5F + angle / math_tau, 2.0F * metal::length(offset)) * extent;
    };
    return {polar.unrolling == warp_unrolling_disc ? unrolled() : center + side * offset, 1.0F, 0.0F};
}

static inline auto warp_moved(const Warp_waves waves, const float2 at, const float2 extent) -> Warp_point {
    const float side = metal::min(extent.x, extent.y);
    const float2 offset = (at - float2(waves.center) * extent) / side;
    const bool rings = waves.radius > 0.0F;
    const float reach = metal::length(offset);
    const Steps<uint(warp_most_rows)> steps(waves.count);
    const auto rippled = [&] {
        const uint field = seeded(waves.seed);
        const float2 spoke = safe_normalize(offset);
        const float4 ring(spoke, rotation(-waves.turn) * spoke);
        const auto band = [&](const uint index) {
            const float2 heading = bearing(waves.direction + waves.spread * (float(index) - 0.5F * float(steps.count - 1U)) / float(metal::max(steps.count, 2U) - 1U));
            return float4(heading * float2(1.0F, -1.0F), -heading.yx);
        };
        const float2 sum = fold(steps, float2(0.0F), [&](const uint index, const float2 held) {
            const float4 draw = unit_draws(int4(0), branch(field, index));
            const float4 frame = rings ? ring : band(index);
            const float wavelength = metal::mix(waves.wavelength.x, waves.wavelength.y, draw.x);
            const float crest = 2.0F * wave_level(waves.profile, safe_div(metal::dot(offset, frame.xy), wavelength) + draw.z + waves.phase) - 1.0F;
            const float middle = rings ? smootherstep(metal::saturate(safe_div(2.0F * reach, metal::abs(wavelength)))) : 1.0F;
            return held + frame.zw * (crest * middle * metal::mix(waves.amplitude.x, waves.amplitude.y, draw.y));
        });
        return float2(waves.amount) * sum * (rings ? 1.0F - reach / waves.radius : 1.0F) * metal::exp(-reach * waves.decay) / float(steps.count);
    };
    return {steps.count == 0U || (rings && reach >= waves.radius) ? at : at + side * rippled(), 1.0F, 0.0F};
}

[[gnu::always_inline]] static inline auto warp_moved(const Warp_turbulence turbulence, const float2 at, const float2 extent) -> Warp_point {
    const float side = metal::min(extent.x, extent.y);
    const float2 offset = (at - 0.5F * extent) / side;
    const auto source = turbulence.source;
    const uint field = seeded(turbulence.seed);
    const bool centered = source.basis == metal_noise_basis_code_perlin && source.perlin.fractal == metal_fractal_code_fbm;
    const bool uniform = source.basis == metal_noise_basis_code_magic || (source.basis == metal_noise_basis_code_wave && source.distortion == 0.0F);
    const auto pair = [&](const uint lane) { return noise_pair(source, float4(offset.x, -offset.y, 0.0F, 0.0F), uint2(branch(field, lane), branch(field, lane + 2U))); };
    const auto level = [&] {
        const float2 first = pair(0U);
        return centered ? 2.0F * first - 1.0F : first - pair(1U);
    };
    return {uniform ? at : at + side * float2(turbulence.amount) * metal::clamp(level(), -1.0F, 1.0F), 1.0F, 0.0F};
}

static inline auto warp_moved(const Warp_edges edges, const float2 at, const float2 extent) -> Warp_point {
    const float down = at.y / extent.y;
    const float2 rolled = 1.0F - metal::smoothstep(0.0F, metal::max(edges.band, FLT_EPSILON), float2(down, 1.0F - down));
    const float2 shift((at.x - 0.5F * extent.x) * edges.pinch * (rolled.x + rolled.y), metal::min(extent.x, extent.y) * edges.curl * (rolled.x - rolled.y));
    return {at + shift, 1.0F, 0.0F};
}

// --- [LISTED_MAPS]

static inline auto warp_rippled(const Warp_ripple ripple, const float2 at, const float2 extent) -> float3 {
    const float side = metal::min(extent.x, extent.y);
    const float2 offset = (at - float2(ripple.center) * extent) / side;
    const float behind = metal::max(ripple.speed * ripple.age - metal::length(offset), 0.0F);
    const float height = metal::exp(-behind * ripple.decay) * metal::sin(behind * ripple.frequency);
    return float3(safe_normalize(offset) * (side * ripple.amplitude * height), height);
}

static inline auto warp_pulled(const Warp_pole pole, const float2 at, const float2 extent) -> float2 {
    const float side = metal::min(extent.x, extent.y);
    const float2 toward = (float2(pole.center) * extent - at) / side;
    const float distance = metal::max(metal::max(metal::length(toward), pole.core), FLT_MIN);
    const float2 along = toward / distance;
    return side * metal::pow(pole.core / distance, pole.exponent) * (pole.strength * along + pole.circulation * float2(-along.y, along.x));
}

static inline auto warp_brush_weight(const Warp_stroke stroke, const float2 at, const float2 extent) -> float {
    const float2 offset = (at - float2(stroke.center) * extent) / metal::min(extent.x, extent.y);
    const float inside = 1.0F - safe_div(metal::length_squared(offset), stroke.radius * stroke.radius, 1.0F);
    return inside > 0.0F ? metal::powr(inside, stroke.falloff) : 0.0F;
}

static inline auto warp_brushed(const Warp_stroke stroke, const float2 at, const float2 extent, const float weight) -> float2 {
    const float2 radial = at - float2(stroke.center) * extent;
    const float2 turned = rotation(-stroke.turn * weight) * radial * metal::exp2(stroke.pressure * weight);
    return turned - radial - weight * metal::min(extent.x, extent.y) * float2(stroke.travel);
}

static inline auto warp_brushed(const device Warp_stroke* const strokes, const uint count, const float2 at, const float2 extent) -> float2 {
    struct Brushed {
        float2 at;
        float2 way;
        float kept;
    };

    return fold(Steps<uint(warp_most_rows)>(count), Brushed{at, float2(0.0F), 1.0F}, [&](const uint index, const Brushed held) {
        const Warp_stroke stroke = strokes[count - 1U - index];
        const float weight = warp_brush_weight(stroke, held.at, extent);
        const float2 moved = weight > 0.0F ? held.kept * warp_brushed(stroke, held.at, extent, weight) : float2(0.0F);
        return Brushed{held.at + moved, held.way + moved, held.kept * (1.0F - weight * metal::saturate(stroke.restored))};
    }).way;
}

static inline auto warp_listed(const Warp_rows rows, const device uchar* const listed, const float2 at, const float2 extent) -> Warp_point {
    const Steps<uint(warp_most_rows)> steps(rows.count);
    const auto summed = [&](const auto move) { return fold(steps, float2(0.0F), [&](const uint index, const float2 held) { return held + move(index); }); };
    const auto way = [&]() -> float2 {
        switch (rows.map.kind) {
        case warp_map_code_ripples:
            return -summed([&, ripples = reinterpret_cast<const device Warp_ripple*>(listed)](const uint index) { return warp_rippled(ripples[index], at, extent).xy; });
        case warp_map_code_poles:
            return -summed([&, poles = reinterpret_cast<const device Warp_pole*>(listed)](const uint index) { return warp_pulled(poles[index], at, extent); });
        case warp_map_code_strokes:
            return warp_brushed(reinterpret_cast<const device Warp_stroke*>(listed), steps.count, at, extent);
        case warp_map_code_homography:
        case warp_map_code_lens:
        case warp_map_code_picture:
        case warp_map_code_polar:
        case warp_map_code_waves:
        case warp_map_code_turbulence:
        case warp_map_code_edges:
            return float2(0.0F);
        }
    };
    return {at + way(), 1.0F, 0.0F};
}

// --- [CHAINS]

template <typename Planes>
struct Warp_chain {
    const device uchar* first;
    const device uchar* end;
    float2 extent;
    float2 period;
    Planes planes;

    [[gnu::always_inline]] auto moved(const device uchar* const record, const Warp_map map, const float2 at) const -> Warp_point {
        switch (map.kind) {
        case warp_map_code_homography:
            return warp_moved(parameters_of<Warp_homography>(record), at);
        case warp_map_code_lens:
            return warp_moved(parameters_of<Warp_lens>(record), at, extent);
        case warp_map_code_picture: {
            const auto picture = parameters_of<Warp_picture>(record);
            return warp_moved(picture, planes(record), at, extent, period);
        }
        case warp_map_code_polar:
            return warp_moved(parameters_of<Warp_polar>(record), at, extent);
        case warp_map_code_waves:
            return warp_moved(parameters_of<Warp_waves>(record), at, extent);
        case warp_map_code_turbulence:
            return warp_moved(parameters_of<Warp_turbulence>(record), at, extent);
        case warp_map_code_edges:
            return warp_moved(parameters_of<Warp_edges>(record), at, extent);
        case warp_map_code_ripples:
        case warp_map_code_poles:
        case warp_map_code_strokes:
            return warp_listed(parameters_of<Warp_rows>(record), payload_after<Warp_rows>(record), at, extent);
        }
    }

    [[gnu::always_inline]] auto operator()(const float2 start) const -> Warp_point {
        struct Walked {
            Warp_point point;
            const device uchar* next;
        };

        const auto step = [&](const uint, const Walked held) __attribute__((always_inline)) {
            const auto map = parameters_of<Warp_map>(held.next);
            const float2 still = held.point.at;
            const float share = varied(map.share, still / extent);
            const bool places = map.kind == warp_map_code_picture && parameters_of<Warp_picture>(held.next).reading == warp_reading_places;
            const bool closes = map.kind == warp_map_code_lens || map.kind == warp_map_code_polar || places;
            const auto stepped = [&]() __attribute__((always_inline)) { return shared_move(still, moved(held.next, map, still), share, closes ? period : float2(0.0F)); };
            const Warp_point reached = share != 0.0F ? stepped() : Warp_point{still, 1.0F, 0.0F};
            return Walked{{reached.at, held.point.coverage * reached.coverage, held.point.delay + reached.delay}, next_record(held.next)};
        };
        return fold(Steps<uint(warp_most_maps)>(), Walked{{start, 1.0F, 0.0F}, first}, step, [&](const Walked held) { return held.next < end && held.point.coverage > 0.0F; }).point;
    }
};
#endif
