#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "meshes.h"
#include "strokes.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/chain.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_maps = 32, warp_most_rows = 1024, warp_most_answers = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Warp_map_code : uint32_t {
    warp_map_code_homography,
    warp_map_code_lens,
    warp_map_code_picture,
    warp_map_code_motion,
    warp_map_code_polar,
    warp_map_code_waves,
    warp_map_code_turbulence,
    warp_map_code_edges,
    warp_map_code_ripples,
    warp_map_code_poles,
    warp_map_code_strokes,
    warp_map_code_faces
} Warp_map_code;

typedef enum __attribute__((enum_extensibility(closed))) Warp_edge : uint32_t {
    warp_edge_open MEANING("The map goes on past the edge, so a later one can bring the picture back"),
    warp_edge_black MEANING("Nothing lies past it"),
    warp_edge_clamp,
    warp_edge_periodic,
    warp_edge_mirror
} Warp_edge;

typedef enum __attribute__((enum_extensibility(closed))) Warp_reading : uint32_t {
    warp_reading_places MEANING("Places in the source as shares of its width and height, with frames back in the third lane and coverage in the fourth"),
    warp_reading_offsets MEANING("Ways to move, in short sides of the source, with the same two lanes"),
    warp_reading_slopes MEANING("Rise of the height in the third lane, over a short side of the source"),
    warp_reading_lattice MEANING("Control points from corner to corner, each the place in the source it shows, as shares"),
    warp_reading_landings MEANING("Nodes that say where the picture lands, in the plane imaging_warp_mesh_plane writes. The higher part lies in front where two land on one place")
} Warp_reading;

typedef enum __attribute__((enum_extensibility(closed))) Warp_unrolling : uint32_t {
    warp_unrolling_none,
    warp_unrolling_disc MEANING("Winds a strip into a disc"),
    warp_unrolling_strip MEANING("Unrolls a disc into a strip")
} Warp_unrolling;

typedef struct Warp_map {
    Warp_map_code kind;
    float share MEANING("Strength, 1 for the whole move and below 0 the other way");
    Warp_edge across MEANING("What lies past the left and right edges of the picture this map shows. The edges of the last picture are those of the sampling");
    Warp_edge down;
    uint32_t fields MEANING("Bytes from this record to the chain of the fields its numbers follow, as field_graph_lower writes it for the record, with the handles of its pictures after it. 0 where "
                            "each stands as stated");
} Warp_map;

typedef struct Warp_homography {
    Warp_map map;
    metal_packed_float4x4 matrix MEANING("Takes a pixel of the result to the source, for row vectors. Its third column gives frames back, so a lag runs evenly across the frame");
} Warp_homography;

typedef struct Warp_lens {
    Warp_map map;
    metal_projection_parameters output MEANING("Lens the result is seen through, the projection of a Lens");
    metal_projection_parameters input MEANING("Lens the source was taken with, its distortion included");
    metal_packed_quaternion turn MEANING("Takes a direction of the result to the source");
} Warp_lens;

typedef struct Warp_picture {
    Warp_map map;
    Warp_reading reading;
    metal_table_texture plane;
    metal_packed_float4x4 gain MEANING("Takes the lanes read to the way right, the way down, the frames back and the coverage, for row vectors. Places meet it with 1 in the fourth lane");
    packed_float2 farthest MEANING("Farthest the plane moves a point, in short sides right and down, for the bound of the chain. 0 where that is not known");
    metal_sampling_code sampling;
    int32_t reach MEANING("Lobes of the Lanczos filter");
    float carried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the first two lanes that a slope adds to itself as offsets");
    uint32_t reserved;
} Warp_picture;

typedef struct Warp_motion {
    Warp_map map;
    float seconds PARAMETER(parameter_unit_second, -1.0e+6F, 1.0e+6F, "Time for which the picture is carried along the motion, below 0 against it");
#ifdef __METAL_VERSION__
    metal::texture2d<float> plane;
#else
    metal_table_texture plane;
#endif
    motion_field field;
    packed_float2 farthest MEANING("Farthest it moves a point, in short sides right and down, 0 where that is not known");
} Warp_motion;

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
} Warp_waves;

typedef struct Warp_turbulence {
    Warp_map map;
    metal_noise_source_parameters source;
    packed_float2 amount MEANING("Farthest the noise moves a point, in short sides right and down");
    metal_seed_parameters seed;
} Warp_turbulence;

typedef struct Warp_edges {
    Warp_map map;
    float band PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the height each edge takes");
    float curl PARAMETER(parameter_unit_short_side, -10.0F, 10.0F, "Short sides both edges roll toward the middle");
    float pinch PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which the edges narrow");
} Warp_edges;

// --- [ROWS]

typedef struct Warp_rows {
    Warp_map map;
    uint32_t count PARAMETER(parameter_unit_one, 0, warp_most_rows, "Ripples, poles, strokes or faces that follow the record");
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

typedef struct Warp_face {
    metal_packed_float4x4 onto MEANING("Takes a pixel of the result to its place on the face, 0 to 1 across and down, for row vectors");
    metal_packed_float4x4 shown MEANING("Takes that place to the source, in pixels");
} Warp_face;

static_assert(sizeof(Warp_map) == 20U && alignof(Warp_map) == 4U && sizeof(Warp_rows) == 24U);
static_assert(sizeof(Warp_homography) == 84U && sizeof(Warp_lens) == 212U && sizeof(Warp_picture) == 120U && sizeof(Warp_motion) == 72U && sizeof(Warp_polar) == 88U);
static_assert(sizeof(Warp_waves) == 96U && sizeof(Warp_turbulence) == 168U && sizeof(Warp_edges) == 32U);
static_assert(sizeof(Warp_ripple) == 32U && sizeof(Warp_pole) == 24U && sizeof(Warp_face) == 128U);
static_assert(__builtin_offsetof(Warp_picture, plane) == 24U && __builtin_offsetof(Warp_picture, farthest) == 96U && __builtin_offsetof(Warp_motion, field) == 32U);

#ifdef __METAL_VERSION__

struct Warp_point {
    float2 at;
    float coverage;
    float delay;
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

    auto turned(metal::float2x2 stretch) const -> metal::float3x3;
    auto through(Warp_lens lens, float2 pixel, Warp_place before, Warp_place after) const -> Warp_attitude;
};

template <size_t Sites>
struct Warp_walk {
    metal::array<Warp_point, Sites> sites;
    Warp_attitude attitude;
};

struct Warp_answer {
    float4 level;
    uint offset;
    uint lanes;
    parameter_scalar scalar;
};

struct Warp_answers {
    metal::array<Warp_answer, warp_most_answers> rows = {};
    uint count = 0U;

    template <typename Record>
    [[gnu::always_inline]] auto stated(const Record plain) const -> Record {
        Record driven = plain;
        each(Steps<uint(warp_most_answers)>(count), [&](const uint index) {
            const Warp_answer row = rows[index];
            field_control{.offset = row.offset, .lanes = row.lanes, .scalar = row.scalar}.store(row.level, reinterpret_cast<thread uchar*>(&driven));
        });
        return driven;
    }
};

struct Table_planes {
    auto operator()(const device uchar* const record) const -> metal_table_texture { return parameters_of<Warp_picture>(record).plane; }

    auto motion(const device uchar* const record) const -> metal::texture2d<float> { return parameters_of<Warp_motion>(record).plane; }
};

struct Warp_alone {
    auto strength(const device uchar*, const float2) const -> float { return 1.0F; }

    [[gnu::always_inline]] auto answers(const device uchar*, const uint, const float2, const float) const -> Warp_answers { return {}; }
};

struct Warp_followed {
    float2 extent;
    float2 pixel;
    bool follows;

    auto strength(const device uchar*, const float2) const -> float { return 1.0F; }

    [[gnu::always_inline]] auto answers(const device uchar* const record, const uint offset, const float2 at, const float time) const -> Warp_answers {
        const float scale = 1.0F / metal::min(extent.x, extent.y);
        const auto followed = [&]() __attribute__((always_inline)) {
            const device uchar* const chain = record + offset;
            const Field_textures textures = Field_textures::behind(chain, extent * scale);
            const Field_site site(Surface_location{float3(at * scale, 0.0F), float3(pixel.x * scale, 0.0F, 0.0F), float3(0.0F, pixel.y * scale, 0.0F)}, time);
            return fields_read(chain, shared_fields(), site, textures, Warp_answers{}, [](const Warp_answers held, const auto read, const Field_sample found) __attribute__((always_inline)) {
                const device field_follower* const following = read.followers() + read.step().own;
                return fold(Steps<uint(warp_most_answers)>(metal::min(uint(read.step().followers), uint(warp_most_answers) - held.count)),
                    held,
                    [&](const uint index, Warp_answers taken) __attribute__((always_inline)) {
                        taken.rows[taken.count] = {following[index].answer(found), following[index].offset, following[index].lanes, following[index].scalar};
                        taken.count += 1U;
                        return taken;
                    });
            });
        };
        return follows && offset != 0U ? followed() : Warp_answers{};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

static inline auto nearest_way(const float2 way, const float2 period) -> float2 { return metal::select(way, way - period * metal::rint(way / metal::max(period, FLT_MIN)), period > 0.0F); }

static inline auto shared_move(const float2 still, const Warp_point moved, const float share, const float2 period) -> Warp_point {
    const bool seen = moved.coverage > 0.0F && present(float3(moved.at, moved.delay));
    const float2 partial = metal::fma(float2(share), nearest_way(moved.at - still, period), still);
    return {!seen ? still : share == 1.0F ? moved.at : partial, metal::mix(1.0F, seen ? moved.coverage : 0.0F, metal::min(metal::abs(share), 1.0F)), seen ? share * moved.delay : 0.0F};
}

static inline auto warp_edged(const Warp_map map, const Warp_point reached, const float2 middle, const float2 extent) -> Warp_point {
    const auto along = [&](const Warp_edge edge, const int axis) -> float2 {
        const float size = extent[axis];
        const float at = reached.at[axis];
        const float turn = at - 2.0F * size * metal::floor(at / (2.0F * size));
        switch (edge) {
        case warp_edge_open:
            return float2(at, 1.0F);
        case warp_edge_black:
            return float2(at, metal::saturate(0.5F + metal::min(at, size - at)));
        case warp_edge_clamp:
            return float2(metal::clamp(at, 0.0F, size), 1.0F);
        case warp_edge_periodic:
            return float2(at - size * metal::floor(middle[axis] / size), 1.0F);
        case warp_edge_mirror:
            return float2(metal::min(turn, 2.0F * size - turn), 1.0F);
        }
    };
    const float2 column = along(map.across, 0);
    const float2 row = along(map.down, 1);
    return {float2(column.x, row.x), reached.coverage * column.y * row.y, reached.delay};
}

static inline auto warp_place(const metal::array<Warp_point, 5> sites, const float2 period) -> Warp_place {
    const auto either = [](const Warp_point first, const Warp_point second) { return first.coverage > 0.0F ? first : second; };
    const Warp_point center = either(sites[0], either(either(sites[1], sites[2]), either(sites[3], sites[4])));
    const auto ways = [&](const Warp_point before, const Warp_point after) {
        const float2 left = nearest_way(center.at - before.at, period);
        const float2 right = nearest_way(after.at - center.at, period);
        return metal::float2x2(before.coverage > 0.0F ? left : right, after.coverage > 0.0F ? right : left);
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

// --- [ATTITUDES]

static inline auto closest_turn(const metal::float2x2 stretch) -> metal::float2x2 {
    const float side = metal::determinant(stretch) < 0.0F ? -1.0F : 1.0F;
    const float2 first = safe_normalize(stretch[0] + side * float2(stretch[1].y, -stretch[1].x));
    const float2 heading = metal::all(first == 0.0F) ? float2(1.0F, 0.0F) : first;
    return metal::float2x2(heading, side * float2(-heading.y, heading.x));
}

inline auto Warp_attitude::turned(const metal::float2x2 stretch) const -> metal::float3x3 {
    const metal::float2x2 flat = closest_turn(stretch * settled);
    return metal::float3x3(float3(flat[0].x, -flat[0].y, 0.0F), float3(-flat[1].x, flat[1].y, 0.0F), float3(0.0F, 0.0F, 1.0F)) * turn;
}

[[gnu::always_inline]] inline auto Warp_attitude::through(const Warp_lens lens, const float2 pixel, const Warp_place before, const Warp_place after) const -> Warp_attitude {
    const float3 seen = direction(lens.output, window_of(lens.output), pixel);
    const float4 taken(lens.turn);
    const metal::float3x3 turning(rotated(taken, float3(1.0F, 0.0F, 0.0F)), rotated(taken, float3(0.0F, 1.0F, 0.0F)), rotated(taken, float3(0.0F, 0.0F, 1.0F)));
    const float area = metal::determinant(after.stretch);
    const metal::float2x2 back(float2(after.stretch[1].y, -after.stretch[0].y), float2(-after.stretch[1].x, after.stretch[0].x));
    const Warp_attitude passed{turning * turned(before.stretch), back * safe_div(1.0F, area), range * view_depth(lens.output, seen) / view_depth(lens.input, rotated(taken, seen))};
    return present(seen) && after.coverage > 0.0F ? passed : *this;
}

// --- [PROJECTIVE_MAPS]

static inline auto warp_moved(const Warp_homography plane, const float2 at) -> Warp_point {
    const float4 moved = transform(plane.matrix) * float4(at, 0.0F, 1.0F);
    return {moved.xy / moved.w, float(moved.w > 0.0F), moved.z};
}

[[gnu::always_inline]] static inline auto warp_moved(const Warp_lens lens, const float2 at, const float2 extent) -> Warp_point {
    const float2 seen = reprojected(lens.output, window_of(lens.output), lens.input, window_of(lens.input), lens.turn, at * extent_of(lens.output) / extent);
    return {seen * extent / extent_of(lens.input), float(present(seen)), 0.0F};
}

// --- [PICTURED_MAPS]

template <typename Height>
[[gnu::always_inline]] static inline auto rise_per_texel(const Height height, const float2 point, const float step) -> float2 {
    const float2 diagonal(1.0F, -1.0F);
    const float2 straight = 2.0F * central_difference(height, point, step);
    const float2 slanted = height(point + step) - height(point - step) + diagonal * (height(point + step * diagonal) - height(point - step * diagonal));
    return (straight + slanted) / (8.0F * step);
}

template <typename Plane>
[[gnu::always_inline]] static inline auto warp_moved(const Warp_picture picture, const Plane plane, const float2 at, const float2 extent, const float2 period) -> Warp_point {
    const metal::float4x4 gain = transform(picture.gain);
    const float2 share = at / extent;
    const float2 size = float2(texture_extent(plane));
    const float side = metal::min(extent.x, extent.y);
    const auto offset = [&](const float4 way) { return Warp_point{at + side * way.xy, metal::saturate(way.w), way.z}; };
    const auto filtered = [&] {
        const Texture_filter filter{picture.sampling, picture.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp};
        const bool cubic = picture.sampling == metal_sampling_code_cubic;
        return cubic ? texture_slopes(plane, share * size, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, Catmull_rom{}).value : sampled(plane, share * size, filter);
    };
    const auto sloped = [&] {
        const Texture_slopes relief = texture_slopes(plane, share * size, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
        return offset(gain * float4(float2(relief.slope[0].z, relief.slope[1].z) * size * side / extent, relief.value.zw) + float4(picture.carried * relief.value.xy, 0.0F, 0.0F));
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
        case warp_reading_places:
            return placed();
        case warp_reading_offsets:
            return offset(gain * filtered());
        case warp_reading_slopes:
            return sloped();
        case warp_reading_lattice:
            return bent();
        case warp_reading_landings:
            return landed();
        }
    };
    return metal::all(size > 0.0F) ? read() : Warp_point{at, 1.0F, 0.0F};
}

[[gnu::always_inline]] static inline auto warp_moved(const Warp_motion motion, const metal::texture2d<float> plane, const float2 at, const float2 extent) -> Warp_point {
    const shading::Motion carried = shading::Motion_reader::over(plane, motion.field, extent)(at, motion.seconds);
    return {at - carried.confidence * carried.offset, 1.0F, 0.0F};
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

static inline auto warp_brushed(const device Warp_stroke* const strokes, const uint count, const float2 place, const float2 shape) -> float2 {
    const auto still = [&](const uint older, const float2 at) {
        return fold(Steps<uint(warp_most_rows)>(older), 0.0F, [&](const uint index, const float held) { return strokes[index].stilled(held, at, shape); });
    };
    return fold(Steps<uint(warp_most_rows)>(count), Warp_brushed{place, float2(0.0F), 1.0F}, [&](const uint index, const Warp_brushed held) {
        const uint order = count - 1U - index;
        const Warp_stroke stroke = strokes[order];
        return stroke.covered(held.at, shape) > 0.0F ? stroke.undone(held, shape, 1.0F - still(order, held.at)) : held;
    }).way;
}

static inline auto warp_faced(const device Warp_face* const faces, const uint count, const float2 at) -> Warp_point {
    struct Nearest {
        float2 place;
        float beyond;
        uint index;
    };

    const Nearest nearest = fold(Steps<uint(warp_most_rows)>(count), Nearest{float2(0.0F), INFINITY, 0U}, [&](const uint index, const Nearest held) {
        const float4 seen = transform(faces[index].onto) * float4(at, 0.0F, 1.0F);
        const float2 place = seen.xy / seen.w;
        const float beyond = seen.w > 0.0F ? metal::length(metal::max(metal::abs(place - 0.5F) - 0.5F, 0.0F)) : INFINITY;
        return beyond < held.beyond ? Nearest{place, beyond, index} : held;
    });
    const auto shown = [&] {
        const float4 seen = transform(faces[nearest.index].shown) * float4(nearest.place, 0.0F, 1.0F);
        return Warp_point{seen.xy / seen.w, float(seen.w > 0.0F), 0.0F};
    };
    return nearest.beyond < INFINITY ? shown() : Warp_point{at, 0.0F, 0.0F};
}

static inline auto warp_listed(const Warp_rows rows, const device uchar* const listed, const float2 at, const float2 extent) -> Warp_point {
    const Steps<uint(warp_most_rows)> steps(rows.count);
    const float side = metal::min(extent.x, extent.y);
    const auto summed = [&](const auto move) { return Warp_point{at - fold(steps, float2(0.0F), [&](const uint index, const float2 held) { return held + move(index); }), 1.0F, 0.0F}; };
    switch (rows.map.kind) {
    case warp_map_code_ripples:
        return summed([&, ripples = reinterpret_cast<const device Warp_ripple*>(listed)](const uint index) { return warp_rippled(ripples[index], at, extent).xy; });
    case warp_map_code_poles:
        return summed([&, poles = reinterpret_cast<const device Warp_pole*>(listed)](const uint index) { return warp_pulled(poles[index], at, extent); });
    case warp_map_code_strokes:
        return {at + side * warp_brushed(reinterpret_cast<const device Warp_stroke*>(listed), steps.count, at / side, extent / side), 1.0F, 0.0F};
    case warp_map_code_faces:
        return warp_faced(reinterpret_cast<const device Warp_face*>(listed), steps.count, at);
    case warp_map_code_homography:
    case warp_map_code_lens:
    case warp_map_code_picture:
    case warp_map_code_motion:
    case warp_map_code_polar:
    case warp_map_code_waves:
    case warp_map_code_turbulence:
    case warp_map_code_edges:
        return {at, 1.0F, 0.0F};
    }
}

// --- [CHAINS]

template <typename Planes, typename Host = Warp_alone>
struct Warp_chain {
    const device uchar* first;
    const device uchar* end;
    float2 extent;
    float2 period;
    Planes planes;
    Host host = {};
    float time = 0.0F;
    uint kinds = ~0U;
    bool posed = false;

    [[gnu::always_inline]] auto moved(const device uchar* const record, const Warp_map map, const thread Warp_answers& answers, const float2 at) const -> Warp_point {
        const Warp_point still{at, 1.0F, 0.0F};
        const bool known = (kinds >> uint(map.kind) & 1U) != 0U;
        switch (map.kind) {
        case warp_map_code_homography:
            return known ? warp_moved(answers.stated(parameters_of<Warp_homography>(record)), at) : still;
        case warp_map_code_lens:
            return known ? warp_moved(answers.stated(parameters_of<Warp_lens>(record)), at, extent) : still;
        case warp_map_code_picture:
            return known ? warp_moved(answers.stated(parameters_of<Warp_picture>(record)), planes(record), at, extent, period) : still;
        case warp_map_code_motion:
            return known ? warp_moved(answers.stated(parameters_of<Warp_motion>(record)), planes.motion(record), at, extent) : still;
        case warp_map_code_polar:
            return known ? warp_moved(answers.stated(parameters_of<Warp_polar>(record)), at, extent) : still;
        case warp_map_code_waves:
            return known ? warp_moved(answers.stated(parameters_of<Warp_waves>(record)), at, extent) : still;
        case warp_map_code_turbulence:
            return known ? warp_moved(answers.stated(parameters_of<Warp_turbulence>(record)), at, extent) : still;
        case warp_map_code_edges:
            return known ? warp_moved(answers.stated(parameters_of<Warp_edges>(record)), at, extent) : still;
        case warp_map_code_ripples:
        case warp_map_code_poles:
        case warp_map_code_strokes:
        case warp_map_code_faces:
            return known ? warp_listed(parameters_of<Warp_rows>(record), payload_after<Warp_rows>(record), at, extent) : still;
        }
    }

    template <size_t Sites>
    [[gnu::always_inline]] auto passed(const device uchar* const record, const thread Warp_walk<Sites>& held) const -> Warp_walk<Sites> {
        const auto map = parameters_of<Warp_map>(record);
        const bool places = map.kind == warp_map_code_picture && parameters_of<Warp_picture>(record).reading == warp_reading_places;
        const bool closes = map.kind == warp_map_code_lens || map.kind == warp_map_code_polar || places;
        const auto reached = fold(Steps<uint(Sites)>(), held.sites, [&](const uint index, metal::array<Warp_point, Sites> sites) __attribute__((always_inline)) {
            const Warp_point still = sites[index];
            const Warp_answers answers = host.answers(record + sizeof(metal_step_header), map.fields, still.at, time);
            const Warp_map stated = answers.stated(map);
            const float share = stated.share * host.strength(record, still.at);
            const auto shifted = [&]() __attribute__((always_inline)) { return shared_move(still.at, moved(record, stated, answers, still.at), share, closes ? period : float2(0.0F)); };
            const Warp_point next = share != 0.0F && still.coverage > 0.0F ? shifted() : Warp_point{still.at, 1.0F, 0.0F};
            sites[index] = {next.at, still.coverage * next.coverage, still.delay + next.delay};
            return sites;
        });
        const auto kept = fold(Steps<uint(Sites)>(map.across != warp_edge_open || map.down != warp_edge_open ? uint(Sites) : 0U),
            reached,
            [&](const uint index, metal::array<Warp_point, Sites> sites) __attribute__((always_inline)) {
                sites[index] = warp_edged(map, reached[index], reached[0].at, extent);
                return sites;
            });
        if constexpr (Sites == 5U) {
            const bool turns = posed && map.kind == warp_map_code_lens && map.share == 1.0F && map.fields == 0U;
            const auto seen = [&]() __attribute__((always_inline)) {
                const auto lens = parameters_of<Warp_lens>(record);
                return held.attitude.through(lens, held.sites[0].at * extent_of(lens.output) / extent, warp_place(held.sites, period), warp_place(kept, period));
            };
            return {kept, turns ? seen() : held.attitude};
        } else {
            return {kept, held.attitude};
        }
    }

    template <size_t Sites>
    [[gnu::always_inline]] auto walked(const metal::array<float2, Sites> starts) const -> Warp_walk<Sites> {
        struct Walked {
            Warp_walk<Sites> walk;
            const device uchar* next;
        };

        const auto begun = fold(Steps<uint(Sites)>(), Warp_walk<Sites>{}, [&](const uint index, Warp_walk<Sites> held) __attribute__((always_inline)) {
            held.sites[index] = {starts[index], 1.0F, 0.0F};
            return held;
        });
        const auto step = [&](const uint, const Walked held) __attribute__((always_inline)) { return Walked{passed(held.next, held.walk), next_record(held.next)}; };
        const auto goes_on = [&](const thread Walked& held) {
            return held.next < end && fold(Steps<uint(Sites)>(), 0.0F, [&](const uint index, const float most) { return metal::max(most, held.walk.sites[index].coverage); }) > 0.0F;
        };
        return fold(Steps<uint(warp_most_maps)>(), Walked{begun, first}, step, goes_on).walk;
    }

    [[gnu::always_inline]] auto operator()(const float2 start) const -> Warp_point { return walked(metal::array<float2, 1>{{start}}).sites[0]; }
};

template <size_t Sites, typename Chain, typename Strength>
[[gnu::always_inline]] static inline auto warp_walked(const Chain chain, const metal::array<float2, Sites> starts, const Strength strength) -> Warp_walk<Sites> {
    const Warp_walk<Sites> whole = chain.walked(starts);
    const auto shared = fold(Steps<uint(Sites)>(), whole, [&](const uint index, Warp_walk<Sites> held) __attribute__((always_inline)) {
        held.sites[index] = shared_move(starts[index], held.sites[index], strength(starts[index]), chain.period);
        return held;
    });
    return {shared.sites, strength(starts[0]) == 1.0F ? whole.attitude : Warp_attitude{}};
}

template <typename Chain, typename Strength>
[[gnu::always_inline]] static inline auto warp_traced(const Chain chain, const float2 start, const Strength strength) -> Warp_point {
    return strength(start) != 0.0F ? warp_walked(chain, metal::array<float2, 1>{{start}}, strength).sites[0] : Warp_point{start, 1.0F, 0.0F};
}
#endif
