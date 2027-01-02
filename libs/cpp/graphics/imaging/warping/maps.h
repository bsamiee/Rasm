#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/patterns/noise.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"

#include "meshes.h"
#include "strokes.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_warp_most_maps = 32, imaging_warp_most_rows = 1024, imaging_warp_most_waves = 64, imaging_warp_most_answers = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

#define WARP_MAPS(STATED, PICTURED, LISTED) \
    STATED(homography) \
    STATED(lens) \
    PICTURED(picture) \
    PICTURED(motion) \
    STATED(polar) \
    STATED(waves) \
    STATED(turbulence) \
    STATED(edges) \
    LISTED(ripple) \
    LISTED(pole) \
    LISTED(stroke) \
    LISTED(face)

#define WARP_CODE(name) imaging_warp_map_kind_##name,
#define WARP_CODES(name) imaging_warp_map_kind_##name##s,

typedef enum __attribute__((enum_extensibility(closed))) imaging_warp_map_kind : uint32_t { WARP_MAPS(WARP_CODE, WARP_CODE, WARP_CODES) } imaging_warp_map_kind;

#undef WARP_CODE
#undef WARP_CODES

typedef enum __attribute__((enum_extensibility(closed))) imaging_warp_edge : uint32_t {
    imaging_warp_edge_open MEANING("The map goes on past the edge, so a later one can bring the picture back"),
    imaging_warp_edge_black MEANING("Nothing lies past it"),
    imaging_warp_edge_clamp,
    imaging_warp_edge_periodic,
    imaging_warp_edge_mirror
} imaging_warp_edge;

typedef enum __attribute__((enum_extensibility(closed))) imaging_warp_reading : uint32_t {
    imaging_warp_reading_places MEANING("Places in the source as shares of its width and height, with frames back in the third lane and coverage in the fourth"),
    imaging_warp_reading_offsets
    MEANING("Ways to move, in short sides of the source, with the same two lanes. Nearest sampling takes each pixel whole with the texel at its middle, as the moves of a sort"),
    imaging_warp_reading_slopes MEANING("Rise of the height in the third lane, over a short side of the source"),
    imaging_warp_reading_lattice MEANING("Control points from corner to corner, each the place in the source it shows, as shares"),
    imaging_warp_reading_landings MEANING("Nodes that say where the picture lands, in the plane imaging_warp_mesh_plane writes. The higher part lies in front where two land on one place")
} imaging_warp_reading;

typedef enum __attribute__((enum_extensibility(closed))) imaging_warp_unrolling : uint32_t {
    imaging_warp_unrolling_none,
    imaging_warp_unrolling_disc MEANING("Winds a strip into a disc"),
    imaging_warp_unrolling_strip MEANING("Unrolls a disc into a strip")
} imaging_warp_unrolling;

typedef struct imaging_warp_map {
    imaging_warp_map_kind kind;
    float share MEANING("Strength, 1 for the whole move and below 0 the other way");
    imaging_warp_edge across MEANING("What lies past the left and right edges of the picture this map shows. The edges of the last picture are those of the sampling");
    imaging_warp_edge down;
    uint32_t fields MEANING("Bytes from this record to the chain of the fields its numbers follow, as field_graph_lower writes it for the record, with the handles of its pictures after it. 0 where "
                            "each stands as stated");
} imaging_warp_map;

typedef struct imaging_warp_homography {
    imaging_warp_map map;
    packed_float4x4 matrix MEANING("Takes a pixel of the result to the source, for row vectors. Its third column gives frames back, so a lag runs evenly across the frame");
} imaging_warp_homography;

typedef struct imaging_warp_lens {
    imaging_warp_map map;
    shading_camera_lens output MEANING("Lens the result is seen through, the projection of a Lens");
    shading_camera_lens input MEANING("Lens the source was taken with, its distortion included");
    packed_quaternion turn MEANING("Takes a direction of the result to the source");
} imaging_warp_lens;

typedef struct SUBJECT(form) imaging_warp_picture {
    imaging_warp_map map;
    imaging_warp_reading reading;
    shading_texture_table plane MEANING("Null where the shift alone moves the picture");
    packed_float4x4 gain MEANING("Takes the lanes read to the way right, the way down, the frames back and the coverage, for row vectors. Places meet it with 1 in the fourth lane");
    packed_float2 farthest MEANING("Farthest the plane and the shift move a point, in short sides right and down, for the bound of the chain. 0 where that is not known");
    shading_texture_filter sampling;
    int32_t reach MEANING("Lobes of the Lanczos filter");
    float carried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the first two lanes that a slope adds to itself as offsets");
    packed_float2 shift MEANING("Way added right and down, in short sides. It can follow a field that no flat texture holds, as the slopes of simulated waves");
    uint32_t reserved;
} imaging_warp_picture;

typedef struct SUBJECT(form) imaging_warp_motion {
    imaging_warp_map map;
    float seconds PARAMETER(parameter_unit_second, -1.0e+6F, 1.0e+6F, "Time for which the picture is carried along the motion, below 0 against it");
#ifdef __METAL_VERSION__
    metal::texture2d<float> plane;
#else
    shading_texture_table plane;
#endif
    shading_motion_field field;
    packed_float2 farthest MEANING("Farthest it moves a point, in short sides right and down, 0 where that is not known");
} imaging_warp_motion;

typedef struct SUBJECT(form) imaging_warp_polar {
    imaging_warp_map map;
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
    imaging_warp_unrolling unrolling;
} imaging_warp_polar;

typedef struct SUBJECT(form) imaging_warp_waves {
    imaging_warp_map map;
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
    shading_wave_profile profile;
    uint32_t count PARAMETER(parameter_unit_one, 0, imaging_warp_most_waves, "Waves added together") USUAL(1, 12);
    shading_random_seed seed;
} imaging_warp_waves;

typedef struct imaging_warp_turbulence {
    imaging_warp_map map;
    field_noise noise MEANING("In short sides from the middle of the picture, up along the second axis");
    packed_float2 amount MEANING("Farthest the noise moves a point, in short sides right and down");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time at which the noise moves the picture");
} imaging_warp_turbulence;

typedef struct SUBJECT(form) imaging_warp_edges {
    imaging_warp_map map SUPPLIED("Position and sampling of this move in the chain");
    float band PARAMETER(parameter_unit_one, 0x1p-126F, 0.5F, "Share of the height each edge takes");
    float curl PARAMETER(parameter_unit_short_side, -10.0F, 10.0F, "Short sides both edges roll toward the middle") USUAL(-0.1F, 0.2F);
    float pinch PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which the edges narrow") USUAL(-0.2F, 0.2F);
} imaging_warp_edges;

typedef struct SUBJECT(form) imaging_warp_rows {
    imaging_warp_map map;
    uint32_t count PARAMETER(parameter_unit_one, 0, imaging_warp_most_rows, "Ripples, poles, strokes or faces that follow the record");
} imaging_warp_rows;

typedef struct SUBJECT(form) imaging_warp_ripple {
    packed_float2 center MEANING("Place of the touch, as shares of the width and height");
    float age PARAMETER(parameter_unit_second, 0.0F, 1.0e+6F, "Time since the touch");
    float amplitude PARAMETER(parameter_unit_short_side, -1.0F, 1.0F, "Short sides a crest pushes the picture outward");
    float frequency PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Radians of the wave over a short side");
    float speed PARAMETER(parameter_unit_per_second, 0.0F, 1.0e+5F, "Short sides the front travels in a second");
    float decay PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Rate at which the wave dies away over a short side behind its front");
    float light PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light on a crest, for a caller that shades one");
} imaging_warp_ripple;

typedef struct SUBJECT(form) imaging_warp_pole {
    packed_float2 center PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place as a share of the picture") USUAL(0.0F, 1.0F);
    float strength PARAMETER(parameter_unit_short_side, -INFINITY, INFINITY, "Short sides it draws the picture in at its core, below 0 away") USUAL(-0.2F, 0.2F);
    float circulation PARAMETER(parameter_unit_short_side, -INFINITY, INFINITY, "Short sides it turns the picture around itself at its core") USUAL(-0.2F, 0.2F);
    float exponent PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Power of distance by which both fall, 1 as around a line and 2 as around a charge") USUAL(0.5F, 3.0F);
    float core PARAMETER(parameter_unit_short_side, 0x1p-126F, INFINITY, "Radius within which both level off") USUAL(0.02F, 0.3F);
} imaging_warp_pole;

typedef struct imaging_warp_face {
    packed_float4x4 onto MEANING("Takes a pixel of the result to its place on the face, 0 to 1 across and down, for row vectors");
    packed_float4x4 shown MEANING("Takes that place to the source, in pixels");
} imaging_warp_face;

static_assert(sizeof(imaging_warp_map) == 20U && alignof(imaging_warp_map) == 4U && sizeof(imaging_warp_rows) == 24U);
static_assert(
    sizeof(imaging_warp_homography) == 84U && sizeof(imaging_warp_lens) == 180U && sizeof(imaging_warp_picture) == 128U && sizeof(imaging_warp_motion) == 72U && sizeof(imaging_warp_polar) == 88U);
static_assert(sizeof(imaging_warp_waves) == 96U && sizeof(imaging_warp_turbulence) == sizeof(field_noise) + 32U && sizeof(imaging_warp_edges) == 32U);
static_assert(sizeof(imaging_warp_ripple) == 32U && sizeof(imaging_warp_pole) == 24U && sizeof(imaging_warp_face) == 128U);
static_assert(__builtin_offsetof(imaging_warp_picture, plane) == 24U && __builtin_offsetof(imaging_warp_picture, shift) == 116U && __builtin_offsetof(imaging_warp_motion, field) == 32U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Warp_point {
    float2 at;
    float coverage;
    float delay;

    auto shared(float2 still, float share, float2 period) const -> Warp_point;
    auto edged(imaging_warp_map map, float2 middle, float2 reach, float2 extent) const -> Warp_point;
};

struct Warp_site {
    float2 at;
    float2 extent;
    float2 period = float2(0.0F);

    auto side() const -> float { return metal::min(extent.x, extent.y); }

    auto offset_from(const float2 center) const -> float2 { return (at - center * extent) / side(); }

    auto moved(const float2 way) const -> Warp_point { return {at + side() * way, 1.0F, 0.0F}; }
};

struct Warp_place {
    float2 at;
    float coverage;
    float delay;
    metal::float2x2 stretch;
    metal::float2x2 bend;

    auto operator()(const float2 within) const -> float2 { return at + stretch * within + bend * (within * within); }

    auto stretched(const float2 within) const -> metal::float2x2 { return stretch + 2.0F * metal::float2x2(bend[0] * within.x, bend[1] * within.y); }
};

struct Warp_attitude {
    metal::float3x3 turn = metal::float3x3(1.0F);
    metal::float2x2 settled = metal::float2x2(1.0F);
    float range = 1.0F;

    auto turned(const metal::float2x2 stretch) const -> metal::float3x3 {
        const metal::float2x2 bent = stretch * settled;
        const float side = metal::determinant(bent) < 0.0F ? -1.0F : 1.0F;
        const float2 first = safe_normalize(bent[0] + side * float2(bent[1].y, -bent[1].x));
        const float2 heading = metal::all(first == 0.0F) ? float2(1.0F, 0.0F) : first;
        const float2 upright = side * float2(-heading.y, heading.x);
        return metal::float3x3(float3(heading.x, -heading.y, 0.0F), float3(-upright.x, upright.y, 0.0F), float3(0.0F, 0.0F, 1.0F)) * turn;
    }

    [[gnu::always_inline]] auto through(const imaging_warp_lens lens, const float2 pixel, const Warp_place before, const Warp_place after) const -> Warp_attitude {
        const float3 seen = direction(lens.output, pixel);
        const float4 taken(lens.turn);
        const metal::float3x3 turning(rotated(taken, float3(1.0F, 0.0F, 0.0F)), rotated(taken, float3(0.0F, 1.0F, 0.0F)), rotated(taken, float3(0.0F, 0.0F, 1.0F)));
        const float area = metal::determinant(after.stretch);
        const metal::float2x2 back(float2(after.stretch[1].y, -after.stretch[0].y), float2(-after.stretch[1].x, after.stretch[0].x));
        const Warp_attitude passed{turning * turned(before.stretch), back * safe_div(1.0F, area), range * view_depth(lens.output, seen) / view_depth(lens.input, rotated(taken, seen))};
        return present(seen) && after.coverage > 0.0F ? passed : *this;
    }
};

template <size_t Sites>
struct Warp_walk {
    metal::array<Warp_point, Sites> sites;
    Warp_attitude attitude;
};

template <typename Host>
struct Warp_chain {
    const device uchar* first;
    const device uchar* end;
    float2 extent;
    float2 period;
    Host host;
    float time;
    bool posed = false;

    [[gnu::always_inline]] static auto uses(const imaging_warp_map_kind kind, const imaging_warp_map_kind code) -> bool { return (Host::kinds() & (1U << uint(code))) != 0U && kind == code; }

    auto moved(const device uchar* record, imaging_warp_map_kind kind, const thread Field_answers<imaging_warp_most_answers>& answers, float2 at) const -> Warp_point;

    template <size_t Sites>
    [[gnu::always_inline]] auto passed(const device uchar* record, const thread Warp_walk<Sites>& held) const -> Warp_walk<Sites>;

    template <size_t Sites, typename Strength>
    [[gnu::always_inline]] auto walked(metal::array<float2, Sites> starts, Strength strength) const -> Warp_walk<Sites>;

    [[gnu::always_inline]] auto traced(float2 start, float share) const -> Warp_point;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

static inline auto folded_place(const shading_texture_wrap wrap, const float at, const float size) -> float {
    const float period = wrap_period(wrap, size);
    const auto cycled = [&] {
        const float turn = at - period * metal::floor(at / period);
        return wrap == shading_texture_wrap_mirror ? metal::min(turn, period - turn) : turn;
    };
    return period <= 0.0F ? at : cycled();
}

static inline auto nearest_way(const float2 way, const float2 period) -> float2 { return metal::select(way, way - period * metal::rint(way / metal::max(period, FLT_MIN)), period > 0.0F); }

inline auto Warp_point::shared(const float2 still, const float share, const float2 period) const -> Warp_point {
    const bool seen = coverage > 0.0F && present(float3(at, delay));
    const float2 partial = metal::fma(float2(share), nearest_way(at - still, period), still);
    return {!seen ? still : share == 1.0F ? at : partial, metal::mix(1.0F, seen ? coverage : 0.0F, metal::min(metal::abs(share), 1.0F)), seen ? share * delay : 0.0F};
}

inline auto Warp_point::edged(const imaging_warp_map map, const float2 middle, const float2 reach, const float2 extent) const -> Warp_point {
    const auto along = [&](const imaging_warp_edge edge, const int axis) -> float2 {
        const float size = extent[axis];
        const float place = at[axis];
        const float held = metal::min(middle[axis] + reach[axis], size) - metal::max(middle[axis] - reach[axis], 0.0F);
        switch (edge) {
        case imaging_warp_edge_open:
            return float2(place, 1.0F);
        case imaging_warp_edge_black:
            return float2(metal::clamp(place, -0.5F, size + 0.5F), metal::saturate(held / (2.0F * reach[axis])));
        case imaging_warp_edge_clamp:
            return float2(metal::clamp(place, 0.0F, size), 1.0F);
        case imaging_warp_edge_periodic:
            return float2(place - size * metal::floor(middle[axis] / size), 1.0F);
        case imaging_warp_edge_mirror:
            return float2(folded_place(shading_texture_wrap_mirror, place, size), 1.0F);
        }
    };
    const float2 column = along(map.across, 0);
    const float2 row = along(map.down, 1);
    return {float2(column.x, row.x), coverage * column.y * row.y, delay};
}

static inline auto warp_place(const metal::array<Warp_point, 5> sites, const float2 period) -> Warp_place {
    const Warp_point center = unrolled<1, 5>(sites[0], [&](const int index, const Warp_point held) { return held.coverage > 0.0F ? held : sites[uint(index)]; });
    const auto ways = [&](const Warp_point before, const Warp_point after) {
        const float2 left = nearest_way(center.at - before.at, period);
        const float2 right = nearest_way(after.at - center.at, period);
        return before.coverage > 0.0F || after.coverage > 0.0F ? metal::float2x2(before.coverage > 0.0F ? left : right, after.coverage > 0.0F ? right : left) : metal::float2x2(0.0F);
    };
    const auto across = ways(sites[1], sites[2]);
    const auto down = ways(sites[3], sites[4]);
    const float covered = (2.0F * sites[0].coverage + sites[1].coverage + sites[2].coverage + sites[3].coverage + sites[4].coverage) / 6.0F;
    return {center.at, covered, center.delay, metal::float2x2(across[0] + across[1], down[0] + down[1]), metal::float2x2(2.0F * (across[1] - across[0]), 2.0F * (down[1] - down[0]))};
}

static inline auto warp_sites(const float2 start, const float2 pixel) -> metal::array<float2, 5> {
    const float2 half_way = 0.5F * pixel;
    return {{start, start - float2(half_way.x, 0.0F), start + float2(half_way.x, 0.0F), start - float2(0.0F, half_way.y), start + float2(0.0F, half_way.y)}};
}

// --- [PROJECTIVE_MAPS]

static inline auto warp_moved(const imaging_warp_homography plane, const Warp_site site) -> Warp_point {
    const float4 moved = transform(plane.matrix) * float4(site.at, 0.0F, 1.0F);
    return {moved.xy / moved.w, float(moved.w > 0.0F), moved.z};
}

[[gnu::always_inline]] static inline auto warp_moved(const imaging_warp_lens lens, const Warp_site site) -> Warp_point {
    const float2 seen = image_point(lens.input, rotated(lens.turn, direction(lens.output, site.at * extent_of(lens.output) / site.extent)));
    return {seen * site.extent / extent_of(lens.input), float(present(seen)), 0.0F};
}

// --- [PICTURED_MAPS]

template <typename Plane>
[[gnu::always_inline]] static inline auto warp_moved(const imaging_warp_picture picture, const Plane plane, const Warp_site site) -> Warp_point {
    const metal::float4x4 gain = transform(picture.gain);
    const float2 extent = site.extent;
    const float2 share = site.at / extent;
    const float2 size = float2(texture_extent(plane));
    const auto offset = [&](const float4 way) { return Warp_point{site.moved(way.xy).at, metal::saturate(way.w), way.z}; };
    const auto filtered = [&] {
        return sampled(plane, share * size, Texture_filter{picture.sampling, picture.reach, shading_texture_wrap_clamp, shading_texture_wrap_clamp, false, catmull_rom_bend});
    };
    const auto sloped = [&] {
        const Texture_slopes relief = texture_slopes(plane, share * size, shading_texture_wrap_clamp, shading_texture_wrap_clamp);
        return offset(gain * float4(float2(relief.slope[0].z, relief.slope[1].z) * size * site.side() / extent, relief.value.zw) + float4(picture.carried * relief.value.xy, 0.0F, 0.0F));
    };
    const auto placed = [&] {
        const float2 turn = float2(site.period > 0.0F);
        const auto place = [&](const float4 stored) { return gain * float4(stored.xyz, 1.0F); };
        const float2 near = place(texel(plane, int2(metal::floor(share * size)), shading_texture_wrap_clamp, shading_texture_wrap_clamp)).xy;
        const float2 reference = metal::select(float2(0.0F), near, present(near));
        const auto weighed = [&](const float4 stored) -> float4 {
            const float4 seen = place(stored);
            return stored.w > 0.0F && present(seen) ? stored.w * float4(reference + nearest_way(seen.xy - reference, turn), seen.z, 1.0F) : float4(0.0F);
        };
        const float4 sum = bilinear(plane, share * size, weighed);
        return Warp_point{safe_div(sum.xy, float2(sum.w)) * extent, metal::saturate(sum.w), safe_div(sum.z, sum.w)};
    };
    const auto bent = [&] {
        const uint2 cells = metal::max(uint2(size), 2U) - 1U;
        const float2 inside = metal::saturate(share);
        const float2 grid = inside * float2(cells);
        const uint2 cell = uint2(metal::min(grid, float2(cells) - 1.0F));
        const float4 across = mesh_weights(grid.x - float(cell.x), cell.x, cells.x)[0];
        const float4 down = mesh_weights(grid.y - float(cell.y), cell.y, cells.y)[0];
        const float4 seen = fold(Steps<16U>(), float4(0.0F), [&](const uint index, const float4 held) {
            const int2 node = metal::clamp(int2(cell) + int2(index % 4U, index / 4U) - 1, int2(0), int2(cells));
            return held + across[index % 4U] * down[index / 4U] * (gain * float4(float4(plane.read(uint2(node))).xyz, 1.0F));
        });
        return Warp_point{(seen.xy + share - inside) * extent, metal::saturate(seen.w), seen.z};
    };
    const auto landed = [&] {
        const float3 seen = warp_landed(plane, share);
        return Warp_point{seen.xy * extent, seen.z, 0.0F};
    };
    const auto read = [&]() -> Warp_point {
        switch (picture.reading) {
        case imaging_warp_reading_places:
            return placed();
        case imaging_warp_reading_offsets:
            return offset(gain * filtered());
        case imaging_warp_reading_slopes:
            return sloped();
        case imaging_warp_reading_lattice:
            return bent();
        case imaging_warp_reading_landings:
            return landed();
        }
    };
    const Warp_point found = metal::all(size > 0.0F) ? read() : Warp_point{site.at, 1.0F, 0.0F};
    return {found.at + site.side() * float2(picture.shift), found.coverage, found.delay};
}

static inline auto warp_moved(const imaging_warp_motion motion, const metal::texture2d<float> plane, const Warp_site site) -> Warp_point {
    const graphics::shading::Motion carried = graphics::shading::Motion_reader::over(plane, motion.field, site.extent)(site.at, motion.seconds);
    return {site.at - carried.confidence * carried.offset, 1.0F, 0.0F};
}

// --- [CENTERED_MAPS]

static inline auto warp_shaped(const imaging_warp_polar polar, const float2 start) -> float2 {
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

static inline auto warp_moved(const imaging_warp_polar polar, const Warp_site site) -> Warp_point {
    const float2 extent = site.extent;
    const auto rolled = [&] {
        const float2 direction = bearing_pi(2.0F * coordinate_remainder(site.at.x, extent.x) / extent.x);
        return float2(direction.y, -direction.x) * site.at.y / (2.0F * extent.y);
    };
    const float2 offset = warp_shaped(polar, polar.unrolling == imaging_warp_unrolling_strip ? rolled() : site.offset_from(float2(polar.center)));
    const auto unrolled = [&] {
        const float angle = metal::any(offset != 0.0F) ? metal::precise::atan2(-offset.x, offset.y) : 0.0F;
        return float2(0.5F + angle / math_tau, 2.0F * metal::length(offset)) * extent;
    };
    return {polar.unrolling == imaging_warp_unrolling_disc ? unrolled() : float2(polar.center) * extent + site.side() * offset, 1.0F, 0.0F};
}

static inline auto warp_moved(const imaging_warp_waves waves, const Warp_site site) -> Warp_point {
    const float2 offset = site.offset_from(float2(waves.center));
    const bool rings = waves.radius > 0.0F;
    const float reach = metal::length(offset);
    const Steps<uint(imaging_warp_most_waves)> steps(waves.count);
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
    return site.moved(steps.count == 0U || (rings && reach >= waves.radius) ? float2(0.0F) : rippled());
}

template <typename Host>
static inline auto warp_moved(const imaging_warp_turbulence& turbulence, const Warp_site site) -> Warp_point {
    const float2 offset = site.offset_from(float2(0.5F));
    const field_noise noise = turbulence.noise;
    const Surface_location place{float3(offset.x, -offset.y, 0.0F), float3(0.0F), float3(0.0F)};
    const auto draw = [&](const uint index) __attribute__((noinline)) { return noise_at<Host>(with<&field_noise::seed>(noise, branch(noise.seed, index)), place, turbulence.time).value; };
    const auto pair = [&](const uint first) { return float2(draw(first), draw(first + 1U)); };
    const float2 first = pair(0U);
    const float2 level = noise.swing() > 0.0F ? 2.0F * first - 1.0F : first - pair(2U);
    return site.moved(float2(turbulence.amount) * metal::clamp(level, -1.0F, 1.0F));
}

static inline auto warp_moved(const imaging_warp_edges edges, const Warp_site site) -> Warp_point {
    const float down = site.at.y / site.extent.y;
    const float2 rolled = 1.0F - metal::smoothstep(0.0F, metal::max(edges.band, FLT_EPSILON), float2(down, 1.0F - down));
    return site.moved(float2(site.offset_from(float2(0.5F)).x * edges.pinch * (rolled.x + rolled.y), edges.curl * (rolled.x - rolled.y)));
}

// --- [LISTED_MAPS]

static inline auto warp_rippled(const imaging_warp_ripple ripple, const Warp_site site) -> float3 {
    const float2 offset = site.offset_from(float2(ripple.center));
    const float behind = metal::max(ripple.speed * ripple.age - metal::length(offset), 0.0F);
    const float height = metal::exp(-behind * ripple.decay) * metal::sin(behind * ripple.frequency);
    return float3(safe_normalize(offset) * (ripple.amplitude * height), height);
}

static inline auto warp_moved(const imaging_warp_rows rows, const device imaging_warp_ripple* const ripples, const Warp_site site) -> Warp_point {
    return site.moved(-fold(Steps<uint(imaging_warp_most_rows)>(rows.count), float2(0.0F), [&](const uint index, const float2 held) { return held + warp_rippled(ripples[index], site).xy; }));
}

static inline auto warp_moved(const imaging_warp_rows rows, const device imaging_warp_pole* const poles, const Warp_site site) -> Warp_point {
    return site.moved(-fold(Steps<uint(imaging_warp_most_rows)>(rows.count), float2(0.0F), [&](const uint index, const float2 held) {
        const imaging_warp_pole pole = poles[index];
        const float2 toward = -site.offset_from(float2(pole.center));
        const float distance = metal::max(metal::max(metal::length(toward), pole.core), FLT_MIN);
        const float2 along = toward / distance;
        return held + metal::pow(pole.core / distance, pole.exponent) * (pole.strength * along + pole.circulation * float2(-along.y, along.x));
    }));
}

static inline auto warp_moved(const imaging_warp_rows rows, const device imaging_warp_stroke* const strokes, const Warp_site site) -> Warp_point {
    const Steps<uint(imaging_warp_most_rows)> steps(rows.count);
    const float2 shape = site.extent / site.side();
    const auto still = [&](const uint older, const float2 at) {
        return fold(Steps<uint(imaging_warp_most_rows)>(older), 0.0F, [&](const uint index, const float held) { return strokes[index].stilled(held, at, shape); });
    };
    return site.moved(fold(steps, Warp_brushed{site.at / site.side(), float2(0.0F), 1.0F}, [&](const uint index, const Warp_brushed held) {
        const uint order = steps.count - 1U - index;
        const imaging_warp_stroke stroke = strokes[order];
        return stroke.covered(held.at, shape) > 0.0F ? stroke.undone(held, shape, 1.0F - still(order, held.at)) : held;
    }).way);
}

static inline auto warp_moved(const imaging_warp_rows rows, const device imaging_warp_face* const faces, const Warp_site site) -> Warp_point {
    struct Nearest {
        float2 place;
        float beyond;
        uint index;
    };

    const Nearest nearest = fold(Steps<uint(imaging_warp_most_rows)>(rows.count), Nearest{float2(0.0F), INFINITY, 0U}, [&](const uint index, const Nearest held) {
        const float4 seen = transform(faces[index].onto) * float4(site.at, 0.0F, 1.0F);
        const float2 place = seen.xy / seen.w;
        const float beyond = seen.w > 0.0F ? metal::length(metal::max(metal::abs(place - 0.5F) - 0.5F, 0.0F)) : INFINITY;
        return beyond < held.beyond ? Nearest{place, beyond, index} : held;
    });
    const auto shown = [&] {
        const float4 seen = transform(faces[nearest.index].shown) * float4(nearest.place, 0.0F, 1.0F);
        return Warp_point{seen.xy / seen.w, float(seen.w > 0.0F), 0.0F};
    };
    return nearest.beyond < INFINITY ? shown() : Warp_point{site.at, 0.0F, 0.0F};
}

// --- [CHAINS]

template <typename Host>
inline auto Warp_chain<Host>::moved(const device uchar* const record, const imaging_warp_map_kind kind, const thread Field_answers<imaging_warp_most_answers>& answers, const float2 at) const
    -> Warp_point {
    const auto by = [&]<typename Map>(const Map plain, const auto... given) __attribute__((always_inline)) {
        const auto stated = Host::follows() ? answers.stated(plain) : plain;
        const Warp_site site{at, extent, period};
        if constexpr (metal::is_same_v<Map, imaging_warp_turbulence>) {
            return warp_moved<Host>(stated, site);
        } else {
            return warp_moved(stated, given..., site);
        }
    };
#define WARP_STATED(name) uses(kind, imaging_warp_map_kind_##name) ? by(parameters_of<imaging_warp_##name>(record)):
#define WARP_PICTURED(name) uses(kind, imaging_warp_map_kind_##name) ? by(parameters_of<imaging_warp_##name>(record), host.plane(parameters_of<imaging_warp_##name>(record), record)):
#define WARP_LISTED(name) \
    uses(kind, imaging_warp_map_kind_##name##s) ? by(parameters_of<imaging_warp_rows>(record), reinterpret_cast<const device imaging_warp_##name*>(payload_after<imaging_warp_rows>(record))):
    return WARP_MAPS(WARP_STATED, WARP_PICTURED, WARP_LISTED) Warp_point{at, 1.0F, 0.0F};
#undef WARP_STATED
#undef WARP_PICTURED
#undef WARP_LISTED
}

template <typename Host>
template <size_t Sites>
[[gnu::always_inline]] inline auto Warp_chain<Host>::passed(const device uchar* const record, const thread Warp_walk<Sites>& held) const -> Warp_walk<Sites> {
    const auto map = parameters_of<imaging_warp_map>(record);
    const auto reads = [&](const imaging_warp_reading reading) { return uses(map.kind, imaging_warp_map_kind_picture) && parameters_of<imaging_warp_picture>(record).reading == reading; };
    const bool lens_map = uses(map.kind, imaging_warp_map_kind_lens);
    const bool closes = lens_map || uses(map.kind, imaging_warp_map_kind_polar) || reads(imaging_warp_reading_places);
    const bool whole = reads(imaging_warp_reading_offsets) && parameters_of<imaging_warp_picture>(record).sampling == shading_texture_filter_nearest;
    const auto reached = fold(Steps<uint(Sites)>(), held.sites, [&](const uint index, metal::array<Warp_point, Sites> sites) {
        const Warp_point still = sites[index];
        const auto answers = Host::follows() && map.fields != 0U ? host.answers(record + sizeof(parameter_step), map, still.at, time) : Field_answers<imaging_warp_most_answers>{};
        const float share = Host::follows() ? answers.stated(map).share : map.share;
        const float2 beside = whole ? still.at - held.sites[0].at : float2(0.0F);
        const auto shifted = [&]() {
            const Warp_point landed = moved(record, map.kind, answers, still.at - beside);
            return Warp_point{landed.at + beside, landed.coverage, landed.delay}.shared(still.at, share, closes ? period : float2(0.0F));
        };
        const Warp_point next = share != 0.0F && still.coverage > 0.0F ? shifted() : Warp_point{still.at, 1.0F, 0.0F};
        sites[index] = {next.at, still.coverage * next.coverage, still.delay + next.delay};
        return sites;
    });
    const auto covered = [&]() {
        if constexpr (Sites == 5U) {
            const Warp_place place = warp_place(reached, period);
            return float4(place.at, metal::max(0.5F * (metal::abs(place.stretch[0]) + metal::abs(place.stretch[1])), 0x1p-10F));
        } else {
            return float4(reached[0].at, float2(0.5F));
        }
    };
    const bool ends = map.across != imaging_warp_edge_open || map.down != imaging_warp_edge_open;
    const float4 pixel = ends ? covered() : float4(0.0F);
    const auto kept = fold(Steps<uint(Sites)>(ends ? uint(Sites) : 0U), reached, [&](const uint index, metal::array<Warp_point, Sites> sites) {
        sites[index] = reached[index].edged(map, pixel.xy, pixel.zw, extent);
        return sites;
    });
    if constexpr (Sites == 5U) {
        const bool turns = posed && lens_map && map.share == 1.0F && map.fields == 0U;
        const auto seen = [&]() __attribute__((always_inline)) {
            const auto lens = parameters_of<imaging_warp_lens>(record);
            return held.attitude.through(lens, held.sites[0].at * extent_of(lens.output) / extent, warp_place(held.sites, period), warp_place(kept, period));
        };
        return {kept, turns ? seen() : held.attitude};
    } else {
        return {kept, held.attitude};
    }
}

template <typename Host>
template <size_t Sites, typename Strength>
[[gnu::always_inline]] inline auto Warp_chain<Host>::walked(const metal::array<float2, Sites> starts, const Strength strength) const -> Warp_walk<Sites> {
    struct Walked {
        Warp_walk<Sites> walk;
        const device uchar* next;
    };

    const Warp_walk<Sites> begun{collected<uint(Sites)>([&](const uint index) { return Warp_point{starts[index], 1.0F, 0.0F}; }), {}};
    const auto step = [&](const uint, const Walked held) __attribute__((always_inline)) { return Walked{passed(held.next, held.walk), next_record(held.next)}; };
    const auto goes_on = [&](const thread Walked& held) {
        return held.next < end && fold(Steps<uint(Sites)>(), 0.0F, [&](const uint index, const float most) { return metal::max(most, held.walk.sites[index].coverage); }) > 0.0F;
    };
    const Warp_walk<Sites> whole = fold(Steps<uint(imaging_warp_most_maps)>(), Walked{begun, first}, step, goes_on).walk;
    const float center = strength(starts[0]);
    const auto shared = fold(Steps<uint(Sites)>(), whole.sites, [&](const uint index, metal::array<Warp_point, Sites> sites) {
        sites[index] = sites[index].shared(starts[index], index == 0U ? center : strength(starts[index]), period);
        return sites;
    });
    return {shared, center == 1.0F ? whole.attitude : Warp_attitude{}};
}

template <typename Host>
[[gnu::always_inline]] inline auto Warp_chain<Host>::traced(const float2 start, const float share) const -> Warp_point {
    return share != 0.0F ? walked(metal::array<float2, 1>{{start}}, [share](const float2) { return share; }).sites[0] : Warp_point{start, 1.0F, 0.0F};
}

#endif
