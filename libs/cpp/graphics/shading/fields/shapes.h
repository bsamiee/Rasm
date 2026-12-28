#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "pictures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "repeats.h"
#include "symmetry.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_distance_field_code : uint32_t {
    metal_distance_field_code_empty,
    metal_distance_field_code_ellipse,
    metal_distance_field_code_box MEANING("Half its size, the radius of its corners as a share of its shorter half side, then their smoothness, 0 for round corners and 1 for continuous ones"),
    metal_distance_field_code_polygon,
    metal_distance_field_code_ring,
    metal_distance_field_code_cross,
    metal_distance_field_code_heart,
    metal_distance_field_code_triangle,
    metal_distance_field_code_capsule,
    metal_distance_field_code_picture MEANING("Figure read from the picture of distances its shape holds: half its size, the length one stored number stands for, 0 where the picture counts its own "
                                              "texels, and the width of its lines, 0 for a filled figure. The second row starts with the number its outline lies at"),
    metal_distance_field_code_repeated MEANING("Next steps read at the nearest copy of a pattern, with both steps of it and the middle of a figure as the frame, and their number third in the second "
                                               "row. A repeat among them stands in the copy of this one"),
    metal_distance_field_code_placed,
    metal_distance_field_code_inverted,
    metal_distance_field_code_banded MEANING("Outline on top of the stack as a line of the width given"),
    metal_distance_field_code_union,
    metal_distance_field_code_difference,
    metal_distance_field_code_intersection,
    metal_distance_field_code_morph
} metal_distance_field_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_field_limit : uint32_t {
    metal_field_limit_repeats MEANING("Repeats that stand in one another at once") = 3U,
    metal_field_limit_stack = 8U,
    metal_field_limit_instructions = 1024U
} metal_field_limit;

typedef struct metal_field_program_parameters {
    uint32_t count;
    uint32_t depth;
} metal_field_program_parameters;

typedef struct metal_field_instruction_parameters {
    metal_distance_field_code operation;
    metal_packed_float3x2 frame;
    packed_float4 first;
    packed_float4 second;
} metal_field_instruction_parameters;

typedef struct metal_focus_parameters {
    metal_field_program_parameters program;
    float feather;
    int32_t power;
    float cap;
} metal_focus_parameters;

static_assert(sizeof(metal_field_program_parameters) == 8U && alignof(metal_field_program_parameters) == 4U);
static_assert(sizeof(metal_field_instruction_parameters) == 60U && alignof(metal_field_instruction_parameters) == 4U);
static_assert(sizeof(metal_focus_parameters) == 20U && alignof(metal_focus_parameters) == 4U);

typedef struct SUBJECT(form) periodic_pulse {
    float rise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period over which it rises");
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period it stays at its height, whose middle lies at a whole turn");
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period over which it falls");
} periodic_pulse;

static_assert(sizeof(periodic_pulse) == 12U && alignof(periodic_pulse) == 4U);

// --- [SHAPE_FIELDS]

typedef struct SUBJECT(form) field_figure {
    metal_field_instruction_parameters shape MEANING("A shape in a frame of its own, or in a list with joins of its own, how the shapes before it join");
    float carried PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Number it brings along, as the height, color or opacity of what it cuts out. Figures that run together mix theirs")
        USUAL(0.0F, 1.0F) SUBJECT(pattern);
} field_figure;

ROWS(field_figure);

typedef struct LANES("distance", "carried", "width", "covered") SUBJECT(form) field_shape {
    field_figure_rows figures;
    field_picture_slot picture MEANING("Distances to the outline of a traced figure in red, below 0 inside it, for the figures that read a picture");
    field_placement place SUBJECT(pattern);
    float joined PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance apart at which two figures of a plain list still run together, in any order, 0 to keep their corners") SUBJECT(pattern);
    uint32_t depth PARAMETER(parameter_unit_one, 0, metal_field_limit_stack, "Shapes its own joins hold at once, 0 for a plain list that takes in every figure");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_shape;

static_assert(sizeof(field_figure) == 64U && alignof(field_figure) == 4U);
static_assert(sizeof(field_shape) == 80U && alignof(field_shape) == 8U && __builtin_offsetof(field_shape, picture) == 16U && __builtin_offsetof(field_shape, joined) == 68U);

// --- [TOUCHES]

typedef struct SUBJECT(form) field_touch {
    packed_float3 place PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Where it lands, in the lengths of the basis of its list");
    float began PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it lands");
    float ended PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it lifts, infinite while it rests");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How hard it lands, 1 for a plain tap") USUAL(0.0F, 2.0F);
} field_touch;

ROWS(field_touch);

typedef struct LANES("ring", "glow", "distance", "seconds") SUBJECT(form) field_touches {
    field_touch_rows touches MEANING("Fingers, drops, steps or blows, in any order");
    field_basis basis;
    uint32_t clock FIELD("Field whose seconds they are timed by, counted from 1, 0 for the time of the picture");
    float speed PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length a ring travels a second, 0 to answer everywhere at once") SUBJECT(motion);
    float wavelength PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from crest to crest, 0 for one swell without rings") SUBJECT(pattern);
    float attack PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time a place takes to rise once the front reaches it") USUAL(0.0F, 1.0F) SUBJECT(motion);
    float decay PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which it then falls to a third") USUAL(0.05F, 3.0F) SUBJECT(motion);
    float fading PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance over which a ring falls to a third on its way, 0 to keep its height") SUBJECT(pattern);
    float glow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the light around a resting touch") SUBJECT(light);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_touches;

static_assert(sizeof(field_touch) == 24U && alignof(field_touch) == 4U);
static_assert(sizeof(field_touches) == 48U && alignof(field_touches) == 8U && __builtin_offsetof(field_touches, speed) == 24U);

#ifdef __METAL_VERSION__

// --- [DISTANCES]

template <typename Number>
struct Shape_sample {
    Number distance;
    float width MEANING("Matter behind the nearest edge, as far as its other side");
    float gap MEANING("Opening before that edge, as far as the next matter") = INFINITY;

    auto scaled(const float size) const -> Shape_sample { return {distance * size, width * size, gap * size}; }

    auto outlined(const float line) const -> Shape_sample;
};

template <typename Number>
Shape_sample(Number, float) -> Shape_sample<Number>;

template <typename Number>
Shape_sample(Number, float, float) -> Shape_sample<Number>;

struct Shape_extent {
    float width;
    float gap;

    static auto joined(const Shape_sample<float> first, const Shape_sample<float> second, const bool facing, const float lowered = 0.0F) -> Shape_extent {
        const bool later = second.distance < first.distance;
        const Shape_sample<float> near = later ? second : first;
        const Shape_sample<float> far = later ? first : second;
        const bool within = far.distance <= metal::max(near.distance, 0.0F);
        const bool apart = facing || far.distance >= near.distance + near.width;
        const float between = apart ? metal::max(near.distance + far.distance - 2.0F * lowered, 0.0F) : INFINITY;
        return {within ? metal::max(near.width, far.width) : near.width, metal::min3(near.gap, far.gap, between)};
    }
};

struct Shape_contour {
    float distance;
    float2 slope;
    float width = INFINITY;
    float gap = INFINITY;
    float variance MEANING("What a pixel hides of the distance beyond its slope") = 0.0F;

    static auto of(const Shape_sample<Dual<2>> drawn) -> Shape_contour { return {drawn.distance.value, drawn.distance.slope, drawn.width, drawn.gap, drawn.distance.variance}; }

    template <typename Shape>
    static auto of(const Shape shape, const float2 point) -> Shape_contour {
        const auto at = Dual_vector<2, 2>::variables(point);
        return of(shape(at[0], at[1]));
    }

    static auto around(const float2 offset, const float radius) -> Shape_contour { return {metal::length(offset) - radius, safe_normalize(offset), 2.0F * radius}; }

    auto turned(const metal::float2x2 frame) const -> Shape_contour { return {distance, frame * slope, width, gap, variance}; }

    auto grown(const float reach) const -> Shape_contour { return {distance - reach, slope, width + 2.0F * reach, metal::max(gap - 2.0F * reach, 0.0F), variance}; }

    auto outlined(const float line) const -> Shape_contour {
        return {metal::abs(distance) - 0.5F * line, metal::copysign(1.0F, distance) * slope, line, metal::max((distance > 0.0F ? gap : width) - line, 0.0F), variance};
    }

    auto area(const float2 pixel = float2(1.0F)) const -> float {
        const float2 reach = pixel * (metal::any(slope != 0.0F) ? metal::abs(slope) : float2(0.0F, 1.0F));
        const float spread = metal::sqrt(metal::length_squared(pixel * slope) / 12.0F + variance);
        const auto before = [&](const float place) { return variance > 0.0F ? normal_survival(metal::min(-place / spread, 8.0F)) : trapezoid_cdf(0.5F * (reach.x + reach.y) + place, reach); };
        const float beyond = gap < INFINITY ? 1.0F - before(gap - distance) : 0.0F;
        return width > 0.0F ? metal::saturate(before(-distance) - before(-distance - width) + beyond) : 0.0F;
    }
};

struct Cap_shape {
    float slant MEANING("Cotangent of the angle its rim meets the face at");

    static auto meeting(const float angle) -> Cap_shape { return {1.0F / metal::tan(angle)}; }

    MEANING("Height of a drop at rest over half its width, where inside is 1 less the square of the way from its middle to its rim") [[gnu::always_inline]] auto operator()(const Dual<2>& inside) const
        -> Dual<2> {
        return inside / (sqrt(inside + slant * slant) + slant);
    }

    MEANING("Mean of its squared slope over that width") auto steepness() const -> float { return metal::log(1.0F + 1.0F / (slant * slant)) * (1.0F + slant * slant) - 1.0F; }
};

struct Outline_place {
    float along;
    float2 slope;
    float length;

    auto count(const float period) const -> float { return Lattice_repeat::fitted(float2(length, 0.0F), float2(period)).count.x; }

    auto turns() const -> float3 { return float3(along, slope) / metal::max(length, FLT_MIN); }
};

template <typename Carried>
[[gnu::always_inline]] static inline auto carried_share(const Carried held, const float share, const float2) -> Carried {
    return share * held;
}

static inline auto carried_share(const Dual<2> held, const float share, const float2 rate) -> Dual<2> { return held * Dual<2>(share, rate); }

template <int N>
static inline auto opposed(const metal::vec<float, N> first, const metal::vec<float, N> second) -> bool {
    return 2.0F * metal::dot(first, second) < -metal::length(first) * metal::length(second);
}

template <typename Carried>
struct Shape_join {
    float reach;
    Carried carried;
    float distance = INFINITY;
    float2 slope = float2(0.0F);
    float steepness = 0.0F;
    float width = 0.0F;
    float gap = INFINITY;
    float weight = 0.0F;
    float variance = 0.0F;

    auto rate() const -> float { return reach > 0.0F ? 6.0F * M_LN2_F / reach : 0.0F; }

    auto counts(const float outside) const -> bool { return outside <= metal::max(distance, 0.0F) + 2.0F * reach; }

    [[gnu::always_inline]] auto joined(const Shape_contour shape, const Carried held) const -> Shape_join {
        const auto share = [&](const float lead) { return reach > 0.0F ? metal::exp2(6.0F * lead / reach) : float(lead == 0.0F); };
        const auto merged = [&]() __attribute__((always_inline)) -> Shape_join {
            const float nearest = metal::min(distance, shape.distance);
            const float kept = share(nearest - distance);
            const float added = share(nearest - shape.distance);
            const Shape_extent extent = Shape_extent::joined({distance, width, gap}, {shape.distance, shape.width, shape.gap}, opposed(slope, shape.slope));
            return {
                reach,
                kept * carried + carried_share(held, added, -rate() * added * shape.slope),
                nearest,
                kept * slope + added * shape.slope,
                kept * steepness + added * metal::length(shape.slope),
                extent.width,
                extent.gap,
                kept * weight + added,
                kept * variance + added * shape.variance
            };
        };
        return shape.distance < INFINITY ? merged() : *this;
    }

    auto contour() const -> Shape_contour {
        const float inverse = safe_div(1.0F, weight);
        const float2 mean = inverse * slope;
        const float hidden = inverse * variance;
        const float aligned = metal::min(safe_div(metal::length(slope), steepness), 1.0F);
        const float stretch = safe_div(1.0F, aligned);
        const float level = weight > 0.0F ? distance - reach / 6.0F * metal::log2(weight) * metal::min(2.0F - 2.0F * aligned * aligned, 1.0F) : distance;
        const float away = metal::min(level > 0.0F ? safe_div(level, aligned, distance) : 2.0F * level / (1.0F + aligned), distance);
        return reach > 0.0F && steepness > 0.0F ? Shape_contour{away, stretch * mean, width, gap, stretch * stretch * hidden} : Shape_contour{level, mean, width, gap, hidden};
    }

    [[gnu::always_inline]] auto mixed() const -> Carried {
        const float inverse = safe_div(1.0F, weight);
        return carried_share(carried, inverse, rate() * inverse * inverse * slope);
    }
};

// --- [AREAS]

struct Shape_bounds {
    float2 half_size;
    float filled MEANING("Share of the box the figure covers");

    static auto disc(const float2 half_size) -> Shape_bounds { return {half_size, M_PI_4_F}; }

    static auto ring(const float radius, const float band) -> Shape_bounds {
        const float hole = metal::saturate(1.0F - safe_div(band, radius, 1.0F));
        return {float2(radius), M_PI_4_F * (1.0F - hole * hole)};
    }

    static auto box(const float2 half_size, const float radius = 0.0F) -> Shape_bounds { return {half_size, 1.0F - safe_div((1.0F - M_PI_4_F) * radius * radius, half_size.x * half_size.y)}; }

    static auto cross(const float2 half_size, const float arm) -> Shape_bounds { return {half_size, safe_div(arm * (half_size.x + half_size.y - arm), half_size.x * half_size.y)}; }
};

struct Disc_moments {
    float4 integral;
    metal::float2x4 slope;
    float spread;

    auto covered() const -> Dual<2> { return {integral.x, float2(slope[0].x, slope[1].x), metal::float2x2(0.0F), integral.x * (1.0F - integral.x)}; }

    auto first(const uint axis) const -> Dual<2> { return {integral[axis + 1U], float2(slope[0][axis + 1U], slope[1][axis + 1U])}; }

    auto bowl() const -> Dual<2> {
        const float power = 4.0F * metal::max(integral.w - metal::length_squared(integral.yz), 0.0F);
        return {integral.x - integral.w, float2(slope[0].x - slope[0].w, slope[1].x - slope[1].w), metal::float2x2(0.0F), 0.0F, power * spread};
    }
};

// --- [OUTLINE_OF_SIDES]

struct Outline_side {
    float reach MEANING("Distance to the side") = INFINITY;
    float level MEANING("Distance to its line or circle, below 0 on the inner side") = -INFINITY;
    float2 normal MEANING("Outward direction there") = 0.0F;
    float bend MEANING("Turn of that direction per meter along the side") = 0.0F;
    float2 nearest MEANING("From the nearest point of the side to here") = 0.0F;
    bool beyond MEANING("Between a bulged side and its chord") = false;
    uint index MEANING("Corner the side leads to") = 0U;

    auto turning(const Surface_location at) const -> Dual<2> {
        const float2 radial = float2(metal::dot(normal, at.dx.xy), metal::dot(normal, at.dy.xy)) * bend;
        const float2 around = float2(wedge(normal, at.dx.xy), wedge(normal, at.dy.xy)) * bend;
        return {0.0F, around, -1.0F * (Dual<2>::outer(around, radial) + Dual<2>::outer(radial, around))};
    }

    auto measured(const Surface_location at) const -> Dual<2> {
        const float2 tangent(-normal.y, normal.x);
        const float2 turn(metal::dot(tangent, at.dx.xy), metal::dot(tangent, at.dy.xy));
        return {level, float2(metal::dot(normal, at.dx.xy), metal::dot(normal, at.dy.xy)), Dual<2>::outer(turn, turn * bend)};
    }

    [[gnu::always_inline]] auto measured(const Dual_vector<2, 2>& at) const -> Dual<2> {
        const float2 tangent(-normal.y, normal.x);
        return composed<2>(Dual<2>(level, normal, Dual<2>::outer(tangent, tangent * bend)), at);
    }
};

struct Outline_corner {
    Dual<2> across MEANING("Distance to the outline with its corner sharp, below 0 inside");
    Dual<2> along MEANING("Distance past the corner along the nearer side");
    Dual<2> tangent MEANING("Length a rounding of radius 1 takes off each side, 0 where no corner is near");
    uint index MEANING("The corner, counted as the outline lists them") = 0U;

    auto rounded(const float radius) const -> Dual<2> {
        const Dual<2> past = along + radius * tangent;
        return past.value > 0.0F ? length(across + radius, past) - radius : across;
    }
};

struct Closed_outline {
    Outline_side first MEANING("Nearest side");
    Outline_side second MEANING("Next nearest");
    float3 last MEANING("Corner reached so far, with the bulge of the side that leaves it");
    bool inside = false;

    auto extended(const float3 next, const float2 point, const uint index) const -> Closed_outline;

    template <uint Most, typename Corner>
    static auto traced(const Steps<Most> corners, const Corner corner, const float2 point) -> Closed_outline;

    template <uint Most, typename Corner, typename Ring>
    static auto traced(const Steps<Most> corners, const Corner corner, const Ring ring, const float2 point) -> Closed_outline;

    auto side() const -> Outline_side;

    auto distance(const Surface_location at) const -> Dual<2> { return side().measured(at); }

    template <typename Inset>
    auto corner(const Surface_location at, const uint count, const Inset inset) const -> Outline_corner;

    [[gnu::always_inline]] auto corner(const Surface_location at, const uint count) const -> Outline_corner {
        return corner(at, count, [](const Dual_vector<2, 2>) { return Dual<2>(); });
    }
};

// --- [FOUR_POINTS_AT_ONCE]

struct Point_lanes {
    float4 x;
    float4 y;

    auto lane(const int index) const -> float2 { return float2(x[index], y[index]); }

    auto squared() const -> float4 { return x * x + y * y; }

    auto length() const -> float4 { return metal::sqrt(squared()); }

    auto turned() const -> Point_lanes { return {y, -x}; }

    auto dot(const Point_lanes other) const -> float4 { return x * other.x + y * other.y; }

    auto chosen(const Point_lanes other, const bool4 select) const -> Point_lanes { return {metal::select(x, other.x, select), metal::select(y, other.y, select)}; }

    static auto along(const float2 axis, const float4 step) -> Point_lanes { return {step * axis.x, step * axis.y}; }

    friend auto operator+(const Point_lanes a, const Point_lanes b) -> Point_lanes { return {a.x + b.x, a.y + b.y}; }

    friend auto operator+(const Point_lanes a, const float2 b) -> Point_lanes { return {a.x + b.x, a.y + b.y}; }

    friend auto operator-(const Point_lanes a, const Point_lanes b) -> Point_lanes { return {a.x - b.x, a.y - b.y}; }

    friend auto operator*(const Point_lanes a, const float4 b) -> Point_lanes { return {a.x * b, a.y * b}; }
};

struct Side_lanes {
    float4 squared MEANING("Square of the distance to the side") = INFINITY;
    float4 level = -INFINITY;
    Point_lanes normal = {};
    uint4 index = 0U;

    auto chosen(const Side_lanes other, const bool4 select) const -> Side_lanes {
        return {metal::select(squared, other.squared, select), metal::select(level, other.level, select), normal.chosen(other.normal, select), metal::select(index, other.index, select)};
    }
};

struct Outline_lanes {
    Side_lanes first;
    Side_lanes second;
    Point_lanes last;
    bool4 inside;

    [[gnu::always_inline]] auto extended(const Point_lanes next, const Point_lanes point, const float bulge, const uint index) const -> Outline_lanes {
        const Point_lanes chord = next - last;
        const Point_lanes offset = point - last;
        const float4 span = chord.length();
        const Point_lanes heading = chord * safe_div(float4(1.0F), span);
        const Point_lanes facing = heading.turned();
        const float4 distance = offset.dot(facing);
        const auto straight = [&] {
            const Point_lanes nearest = offset - heading * metal::clamp(offset.dot(heading), float4(0.0F), span);
            return Side_lanes{nearest.squared(), distance, facing, uint4(index)};
        };
        const auto arced = [&] {
            const float sign = metal::copysign(1.0F, bulge);
            const float square = bulge * bulge;
            const float4 radius = span * ((1.0F + square) / (4.0F * metal::abs(bulge)));
            const float4 shift = span * ((1.0F - square) / (4.0F * bulge));
            const Point_lanes spoke = offset - chord * 0.5F + facing * shift;
            const float4 radial = metal::max(spoke.length(), FLT_MIN);
            const float4 level = (offset.dot(offset - chord) + 2.0F * shift * distance) / (radial + radius);
            const Point_lanes outward = spoke * (sign / radial);
            const bool4 on_arc = outward.dot(facing) * (1.0F + square) >= 1.0F - square;
            const float4 nearest = metal::min(offset.squared(), (point - next).squared());
            return Side_lanes{metal::select(nearest, level * level, on_arc), sign * level, outward, uint4(index)};
        };
        const Side_lanes side = bulge == 0.0F ? straight() : arced();
        const bool4 crossed = ((last.y > point.y) != (next.y > point.y)) && point.x < last.x + safe_div(offset.y * chord.x, chord.y);
        const bool4 beyond = bulge != 0.0F && side.level * bulge < 0.0F && distance * bulge > 0.0F;
        const bool4 nearer = span > 0.0F && side.squared < first.squared;
        const bool4 closer = span > 0.0F && side.squared < second.squared;
        return {first.chosen(side, nearer), second.chosen(side, closer).chosen(first, nearer), next, (inside != crossed) != beyond};
    }
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PULSES]

static inline float pulse_level(const periodic_pulse pulse, const float turns) {
    const float from = turns + pulse.rise + 0.5F * pulse.hold;
    const float passed = from - __builtin_floorf(from);
    const float beyond = passed - pulse.rise - pulse.hold;
    const float rising = passed < pulse.rise ? passed / pulse.rise : 1.0F;
    const float falling = beyond <= 0.0F ? 0.0F : beyond < pulse.fall ? beyond / pulse.fall : 1.0F;
    return rising * rising * (3.0F - 2.0F * rising) * (1.0F - falling * falling * (3.0F - 2.0F * falling));
}

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
template <typename T, typename Passed, typename Level>
static inline auto periodic_mean(const T position, const float footprint, const T whole, const Passed passed, const Level level) -> T {
#pragma METAL fp math_mode(safe)
    constexpr float least = 0x1p-16F;
    const T at = metal::fract(position);
    const T first = at - 0.5F * footprint;
    const T last = at + 0.5F * footprint;
    const auto before = [&](const T point) { return metal::floor(point) * whole + passed(T(metal::fract(point))); };
    return footprint > least ? metal::saturate((before(last) - before(first)) / (last - first)) : level(at);
}

template <typename T>
static inline auto periodic_distance(const T level) -> T {
    return metal::abs(level - metal::round(level));
}

template <typename T>
static inline auto periodic_area(const T start, const T length, const float position, const float footprint) -> T {
    return periodic_mean(T(metal::fract(position) - start), footprint, length, [&](const T share) { return metal::min(share, length); }, [&](const T share) { return T(share < length); });
}

static inline auto strip_coverage(const float position, const float footprint, const float diameter) -> float {
    const float duty = metal::saturate(diameter);
    return periodic_area(-0.5F * duty, duty, position, footprint);
}

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return premultiply(color, metal::saturate(coverage)); }

template <typename T>
static inline auto pulse_mean(const periodic_pulse pulse, const T turns, const float footprint) -> T {
    const auto rising = [&](const T share) { return metal::saturate(share / metal::max(pulse.rise, FLT_MIN)); };
    const auto falling = [&](const T share) { return metal::saturate((share - pulse.rise - pulse.hold) / metal::max(pulse.fall, FLT_MIN)); };
    const auto ramp = [](const T share) { return share * share * (3.0F - 2.0F * share); };
    const auto grown = [](const T share) { return share * share * share * (1.0F - 0.5F * share); };
    const auto passed = [&](const T share) {
        const T up = rising(share);
        const T down = falling(share);
        return pulse.rise * grown(up) + metal::clamp(share - pulse.rise, T(0.0F), T(pulse.hold)) + pulse.fall * (down - grown(down));
    };
    const auto level = [&](const T share) { return ramp(rising(share)) * (1.0F - ramp(falling(share))); };
    return periodic_mean(T(turns + pulse.rise + 0.5F * pulse.hold), footprint, T(pulse.hold + 0.5F * (pulse.rise + pulse.fall)), passed, level);
}

// --- [NUMBERS]

static inline auto primal(const float level) -> float { return level; }

template <int N>
static inline auto primal(const Dual<N> level) -> float {
    return level.value;
}

static inline auto abs(const float level) -> float { return metal::abs(level); }

static inline auto sqrt(const float level) -> float { return metal::sqrt(level); }

static inline auto powr(const float level, const float exponent) -> float { return metal::fast::powr(level, exponent); }

static inline auto min(const float first, const float second) -> float { return metal::min(first, second); }

static inline auto max(const float first, const float second) -> float { return metal::max(first, second); }

static inline auto length(const float x, const float y) -> float { return metal::length(float2(x, y)); }

static inline auto opposed(const float, const float) -> bool { return false; }

template <int N>
static inline auto opposed(const Dual<N>& first, const Dual<N>& second) -> bool {
    return opposed(first.slope, second.slope);
}

static inline auto chained(const Dual<2> level, const float, const float) -> float { return level.value; }

template <int N>
static inline auto chained(const Dual<2> level, const Dual<N> x, const Dual<N> y) -> Dual<N> {
    return composed<2>(level, Dual_vector<2, N>{{{x, y}}});
}

// --- [GEOMETRY]

template <typename Number>
static inline auto segment_distance_squared(const Number x, const Number y, const float2 start, const float2 end) -> Number {
    const float2 edge = end - start;
    const float2 rate = edge * safe_div(1.0F, metal::length_squared(edge));
    const Number across = x - start.x;
    const Number up = y - start.y;
    const Number along = min(max(across * rate.x + up * rate.y, 0.0F), 1.0F);
    const Number beside = across - along * edge.x;
    const Number above = up - along * edge.y;
    return beside * beside + above * above;
}

template <typename Number>
static inline auto corner_distance(const Number x, const Number y) -> Number {
    return length(max(x, 0.0F), max(y, 0.0F)) + min(max(x, y), 0.0F);
}

static inline auto field_extent(const float2 extent) -> float2 { return float2(extent.x, extent.y > 0.0F && metal::isfinite(extent.y) ? extent.y : extent.x); }

static inline auto hexagon_rounded(const float2 axial) -> float2 {
    const float3 cube = float3(axial, -axial.x - axial.y);
    const float3 rounded = metal::round(cube);
    const float3 error = metal::abs(rounded - cube);
    const bool fix_x = error.x > metal::max(error.y, error.z);
    return metal::select(rounded.xy, -rounded.yx - rounded.z, bool2(fix_x, !fix_x && error.y > error.z));
}

// --- [OPERATORS]

template <typename Number>
static inline auto smooth_minimum(const Number first, const Number second, const float smoothing) -> Number {
    const Number low = min(first, second);
    const Number overlap = smoothing - abs(first - second);
    return primal(overlap) > 0.0F ? low - overlap * overlap * (0.25F / smoothing) : low;
}

template <typename Number>
static inline auto smooth_maximum(const Number first, const Number second, const float smoothing) -> Number {
    return -smooth_minimum(-first, -second, smoothing);
}

template <int N>
[[gnu::always_inline]] static inline auto exponential_maximum(const Dual<N>& first, const Dual<N>& second, const float rounding, const float least = -INFINITY) -> Dual<N> {
    const bool later = second.value > first.value;
    const Dual<N> high = select(first, second, later);
    const Dual<N> low = select(second, first, later);
    const auto rounded = [&]() __attribute__((always_inline)) {
        const float2 scaled = metal::exp((float2(low.value, least) - high.value) / rounding);
        const float total = 1.0F + (scaled.x - scaled.y);
        const float2 share = float2(1.0F, scaled.x) / total;
        const float2 power = share * share;
        const metal::vec<float, N> slope = share.x * high.slope + share.y * low.slope;
        const auto bent = [&](const Dual<N>& side) __attribute__((always_inline)) { return side.curvature + Dual<N>::outer(side.slope, (side.slope - slope) / rounding); };
        return Dual<N>{
            high.value + rounding * metal::log(total),
            slope,
            share.x * bent(high) + share.y * bent(low),
            metal::dot(power, float2(high.variance, low.variance)),
            power.x * high.slope_covariance + power.y * low.slope_covariance
        };
    };
    return rounding > 0.0F && low.value > least ? rounded() : high;
}

template <int N>
[[gnu::always_inline]] static inline auto resolved_maximum(const Dual<N>& first, const Dual<N>& second, const float rounding, const float least = -INFINITY) -> Dual<N> {
    const auto crossed = [&]() __attribute__((always_inline)) {
        constexpr float crossing = 1.0F / 6.0F;
        constexpr float farthest = 32.0F;
        const metal::vec<float, N> turn = first.slope - second.slope;
        const float blurred = crossing * metal::length(turn);
        const float width = rounding + blurred;
        const float odds = metal::exp(-metal::min(safe_div(metal::abs(first.value - second.value), width, farthest), farthest));
        const float shared = safe_div(blurred, width) * odds / ((1.0F + odds) * (1.0F + odds));
        const Dual<N> hidden(
            0.0F, 0.0F, metal::matrix<float, N, N>(0.0F), (first.variance + second.variance) * shared, (first.slope_covariance + second.slope_covariance + Dual<N>::outer(turn, turn)) * shared);
        return exponential_maximum(first, second, width, least) + hidden;
    };
    return metal::min(first.value, second.value) > least ? crossed() : exponential_maximum(first, second, rounding, least);
}

template <typename Number>
inline auto Shape_sample<Number>::outlined(const float line) const -> Shape_sample {
    return {abs(distance) - 0.5F * line, line, metal::max((primal(distance) > 0.0F ? gap : width) - line, 0.0F)};
}

// --- [FIGURES]

static inline auto superellipse(const float2 extent, const float exponent) {
    return [=](const auto x, const auto y) {
        const float2 inverse = 1.0F / extent;
        const float interior = metal::min(extent.x, extent.y);
        const auto across = abs(x) * inverse.x;
        const auto up = abs(y) * inverse.y;
        const auto longest = max(across, up);
        const auto measured = [&] {
            const bool round = exponent == 2.0F;
            const bool radial = exponent < 1.0F;
            const float2 rate = primal(across) >= primal(up) ? inverse : inverse.yx;
            const auto ratio = max(min(across, up) / longest, FLT_MIN);
            const auto bend = round ? ratio : powr(ratio, radial ? exponent : exponent - 1.0F);
            const auto sum = 1.0F + (radial ? bend : ratio * bend);
            const auto root = round ? sqrt(sum) : powr(sum, 1.0F / exponent);
            const auto norm = longest * root;
            const auto unit = radial ? length(x, y) / norm : sum / (root * sqrt(rate.x * rate.x + bend * bend * (rate.y * rate.y)));
            const auto inside = min(norm, 1.0F);
            return (norm - 1.0F) * (interior + inside * inside * (3.0F - 2.0F * inside) * (unit - interior));
        };
        return Shape_sample{primal(longest) > 0.0F ? measured() : decltype(measured())(-interior), 2.0F * interior};
    };
}

static inline auto rounded_box(const float2 extent, const float radius, const float exponent = 2.0F) {
    return [=](const auto x, const auto y) {
        const auto across = abs(x) - (extent.x - radius);
        const auto up = abs(y) - (extent.y - radius);
        const bool curved = exponent != 2.0F && radius > 0.0F && metal::min(primal(across), primal(up)) > 0.0F;
        return Shape_sample{curved ? superellipse(float2(radius), exponent)(across, up).distance : corner_distance(across, up) - radius, 2.0F * metal::min(extent.x, extent.y)};
    };
}

static inline auto superellipse_ring(const float2 extent, const float exponent, const float band) {
    return [=](const auto x, const auto y) {
        const auto outer = superellipse(extent, exponent)(x, y);
        return Shape_sample{outer.distance + 0.5F * band, outer.width - band}.outlined(band);
    };
}

static inline auto cross_bars(const float2 extent, const float arm, const float radius) {
    return
        [=](const auto x, const auto y) { return Shape_sample{min(rounded_box(float2(extent.x, arm), radius)(x, y).distance, rounded_box(float2(arm, extent.y), radius)(x, y).distance), 2.0F * arm}; };
}

static inline auto triangle(const float2 extent, const float apex, const float roundness) {
    return [=](const auto x, const auto y) {
        const metal::float3x2 corners(-extent, float2(extent.x, -extent.y), float2(apex * extent.x, extent.y));
        const float3 sides(metal::distance(corners[1], corners[2]), metal::distance(corners[2], corners[0]), metal::distance(corners[0], corners[1]));
        const float inverse = 1.0F / (sides.x + sides.y + sides.z);
        const float twice_area = 4.0F * extent.x * extent.y;
        const float2 incenter = corners * sides * inverse;
        const auto drawn = [&](const int index) { return metal::mix(incenter, corners[index], 1.0F - roundness); };
        const float2 a = drawn(0);
        const float2 b = drawn(1);
        const float2 c = drawn(2);
        const float2 point(primal(x), primal(y));
        const auto apart = [&](const float2 start, const float2 end) { return segment_distance_squared(x, y, start, end); };
        const auto nearest = sqrt(min(min(apart(a, b), apart(b, c)), apart(c, a)));
        const bool inside = metal::min3(wedge(b - a, point - a), wedge(c - b, point - b), wedge(a - c, point - c)) > 0.0F;
        return Shape_sample{(inside ? -nearest : nearest) - roundness * twice_area * inverse, twice_area / metal::max3(sides.x, sides.y, sides.z)};
    };
}

static inline auto capsule(const float2 start, const float2 end, const float from, const float to) {
    return [=](const auto x, const auto y) {
        const float2 axis = end - start;
        const float2 rate = axis * safe_div(1.0F, metal::length_squared(axis));
        const float lean = from - to;
        const float slant = metal::sqrt(metal::max(metal::length_squared(axis) - lean * lean, 0.0F));
        const auto across = x - start.x;
        const auto up = y - start.y;
        const auto beside = abs(across * rate.y - up * rate.x);
        const auto along = across * rate.x + up * rate.y;
        const float place = slant > 0.0F ? primal(along) - lean * primal(beside) / slant : float(lean < 0.0F);
        const auto distance = place <= 0.0F ? length(across, up) - from : place >= 1.0F ? length(x - end.x, y - end.y) - to : beside * slant + along * lean - from;
        return Shape_sample{distance, 2.0F * metal::mix(from, to, metal::saturate(place))};
    };
}

template <typename Shape>
static inline auto stretched(const Shape shape, const float2 scale) {
    return [=](const auto x, const auto y) {
        const float2 inverse = 1.0F / scale;
        const float narrow = metal::min(scale.x, scale.y);
        const auto even = [&] { return shape(x * inverse.x, y * inverse.x).scaled(narrow); };
        const auto uneven = [&] {
            const auto drawn = shape(Dual<2>(primal(x) * inverse.x, float2(inverse.x, 0.0F)), Dual<2>(primal(y) * inverse.y, float2(0.0F, inverse.y)));
            const Dual<2> steepness = length(gradient(drawn.distance));
            return Shape_sample{chained(steepness.value > 0.0F ? drawn.distance / steepness : drawn.distance * narrow, x, y), drawn.width * narrow, drawn.gap * narrow};
        };
        return scale.x == scale.y ? even() : uneven();
    };
}

static inline auto star_polygon(const float2 extent, const float sides, const float inset, const float roundness) {
    return stretched(
        [=](const auto x, const auto y) {
            const float2 half_sector = bearing(M_PI_F / sides);
            const float valley = half_sector.x * (1.0F - inset);
            const float2 turn = bearing(math_tau / sides * metal::rint(metal::precise::atan2(primal(x), primal(y)) * sides / math_tau));
            const auto across = abs(x * turn.x - y * turn.y);
            const auto up = x * turn.y + y * turn.x;
            const float2 tip(0.0F, 1.0F - roundness);
            const float2 notch = tip.y * valley * half_sector.yx;
            const auto apart = sqrt(segment_distance_squared(across, up, tip, notch));
            return Shape_sample{(wedge(notch - tip, float2(primal(across), primal(up)) - tip) < 0.0F ? -apart : apart) - roundness, 1.0F + valley};
        },
        field_extent(extent));
}

static inline auto heart(const float2 extent) {
#pragma METAL fp math_mode(safe)
    constexpr float2 lobe(0.25F, 0.75F);
    constexpr float radius = 0.25F * M_SQRT2_F;
    return stretched(
        [=](const auto x, const auto y) {
            const auto across = abs(x);
            const auto up = y + 0.5F * (lobe.y + radius);
            const auto sum = across + up;
            const auto pointed = [&] {
                const auto foot = max(sum, 0.0F) * 0.5F;
                const auto below = up - 1.0F;
                const auto apart = sqrt(min((across - foot) * (across - foot) + (up - foot) * (up - foot), across * across + below * below));
                return primal(across) < primal(up) ? -apart : apart;
            };
            return Shape_sample{primal(sum) > 1.0F ? length(across - lobe.x, up - lobe.y) - radius : pointed(), 2.0F * radius};
        },
        field_extent(extent) / (lobe.x + radius));
}

// --- [RECTANGLES]

static inline auto corner_extent(const float2 half_size, const float radius) -> float { return metal::clamp(radius, 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F)); }

static inline auto corner_radius(const float4 radii, const float2 local) -> float {
    const float2 sides = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    return metal::select(sides.x, sides.y, local.y > 0.0F);
}

struct Rounded_corner {
    float extent;
    float exponent;

    static auto of(const float2 half_size, const float radius, const float smoothness) -> Rounded_corner {
        constexpr Rounded_corner continuous{1.52866495F, 3.2588473F};
        const float sides = safe_div(metal::min(half_size.x, half_size.y), radius, continuous.extent);
        const float share = smoothness * metal::saturate((sides - 1.0F) / (continuous.extent - 1.0F));
        return {corner_extent(half_size, radius * metal::mix(1.0F, continuous.extent, share)), metal::mix(2.0F, continuous.exponent, share)};
    }

    auto length() const -> float {
        const float bend = exponent - 2.0F;
        return extent * (M_PI_2_F + bend * (0.15158887F + bend * (0.0069471353F * bend - 0.043099259F)));
    }

    auto passed(const float turn) const -> float {
        const float bend = exponent - 2.0F;
        const float2 waves(-0.012781819F + bend * (0.0049417172F - 0.0013335692F * bend), -0.00085005F);
        return turn + bend * metal::dot(waves, metal::sinpi(turn * float2(2.0F, 4.0F)));
    }
};

struct Rounded_rectangle {
    float2 half_size;
    float4 radii;
    float smoothness;

    template <typename Number>
    auto operator()(const Number x, const Number y) const -> Shape_sample<Number> {
        const Rounded_corner corner = Rounded_corner::of(half_size, corner_radius(radii, float2(primal(x), primal(y))), smoothness);
        return rounded_box(half_size, corner.extent, corner.exponent)(x, y);
    }

    auto quarter(const float2 side) const -> float {
        const Rounded_corner corner = Rounded_corner::of(half_size, corner_radius(radii, side), smoothness);
        return half_size.x + half_size.y - 2.0F * corner.extent + corner.length();
    }

    auto length() const -> float { return quarter(float2(1.0F, -1.0F)) + quarter(float2(1.0F)) + quarter(float2(-1.0F, 1.0F)) + quarter(float2(-1.0F)); }

    auto place(const float2 local, const Shape_contour contour) const -> Outline_place {
        const float whole = length();
        const Rounded_corner corner = Rounded_corner::of(half_size, corner_radius(radii, local), smoothness);
        const float inverse = safe_div(1.0F, metal::length(contour.slope));
        const float2 outward = inverse * contour.slope;
        const bool2 beyond = local > 0.0F;
        const float2 foot = metal::max(metal::select(float2(-1.0F), float2(1.0F), beyond) * (local - contour.distance * inverse * outward), 0.0F);
        const float2 inner = half_size - corner.extent;
        const float2 arm = foot - inner;
        const float2 apart = metal::abs(local) - inner;
        const auto curved = [&] { return inner.x + corner.length() * corner.passed(M_2_PI_F * metal::precise::atan2(arm.x, arm.y)); };
        const float reach = metal::min(arm.x, arm.y) > 0.0F ? curved() : arm.y > arm.x ? foot.x : quarter(local) - foot.y;
        const float spread = metal::min(apart.x, apart.y) > 0.0F ? metal::length(metal::max(arm, 0.0F)) / metal::length(apart) : 1.0F;
        const float right = quarter(float2(1.0F, -1.0F)) + quarter(float2(1.0F));
        const float start = beyond.y ? right : beyond.x ? 0.0F : whole;
        return {start + (beyond.x == beyond.y ? -reach : reach), spread * float2(-outward.y, outward.x), whole};
    }
};

// --- [SAMPLES]

template <typename Number = float>
static inline auto shape_empty() -> Shape_sample<Number> {
    return Shape_sample<Number>{Number(INFINITY), 0.0F};
}

template <typename Shape>
static inline auto shape_sample(const Shape shape, const float2 point) -> Shape_sample<float> {
    const auto drawn = shape(point.x, point.y);
    return Shape_sample<float>{drawn.distance, drawn.width, drawn.gap};
}

template <typename Number>
static inline auto shape_inverted(const Shape_sample<Number> shape) -> Shape_sample<Number> {
    return Shape_sample<Number>{-shape.distance, shape.gap, shape.width};
}

template <typename Number>
[[gnu::always_inline]] static inline auto shape_union(const Shape_sample<Number> first, const Shape_sample<Number> second, const float smoothing) -> Shape_sample<Number> {
    const auto plain = [](const Shape_sample<Number> shape) { return Shape_sample<float>{primal(shape.distance), shape.width, shape.gap}; };
    const Number distance = smooth_minimum(first.distance, second.distance, smoothing);
    const float lowered = smoothing > 0.0F && primal(distance) < INFINITY ? primal(min(first.distance, second.distance)) - primal(distance) : 0.0F;
    const Shape_extent extent = Shape_extent::joined(plain(first), plain(second), opposed(first.distance, second.distance), lowered);
    return Shape_sample<Number>{distance, extent.width, extent.gap};
}

template <typename Number>
[[gnu::always_inline]] static inline auto shape_difference(const Shape_sample<Number> first, const Shape_sample<Number> second, const float smoothing) -> Shape_sample<Number> {
    return shape_inverted(shape_union(shape_inverted(first), second, smoothing));
}

template <typename Number>
[[gnu::always_inline]] static inline auto shape_intersection(const Shape_sample<Number> first, const Shape_sample<Number> second, const float smoothing) -> Shape_sample<Number> {
    return shape_inverted(shape_union(shape_inverted(first), shape_inverted(second), smoothing));
}

template <typename Number>
[[gnu::always_inline]] static inline auto shape_morph(const Shape_sample<Number> first, const Shape_sample<Number> second, const float progress) -> Shape_sample<Number> {
#pragma METAL fp math_mode(safe)
    const auto passed = [=](const auto from, const auto to) { return metal::isinf(primal(from)) ? from : metal::isinf(primal(to)) ? to : from * (1.0F - progress) + to * progress; };
    const bool open = first.width == 0.0F || second.width == 0.0F;
    const auto between = [&] { return Shape_sample<Number>{open ? Number(INFINITY) : passed(first.distance, second.distance), passed(first.width, second.width), passed(first.gap, second.gap)}; };
    return progress == 0.0F ? first : progress == 1.0F ? second : between();
}

// --- [PICTURES]

struct No_pictures {
    template <typename Number>
    auto operator()(const metal_field_instruction_parameters, const Number, const Number) const -> Number {
        return Number(INFINITY);
    }
};

MEANING("Distance to the figure a step reads from a picture, laid about the middle over twice its half size. Past two texels a pixel takes it from its ink, as the mean loses thin limbs") template <
    typename Texture>
[[gnu::always_inline]] static inline auto picture_distance(const Texture picture, const metal_field_instruction_parameters step, const Dual<2>& across, const Dual<2>& up) -> Dual<2> {
    const float4 stated = step.first;
    const float outline = step.second.x;
    const float2 size = float2(texture_extent(picture));
    const float2 rate = 0.5F / stated.xy;
    const auto read = [&]() __attribute__((always_inline)) -> Dual<2> {
        const Filtered_picture<Texture> distances{picture, field_sampling_smooth, {{metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp}}};
        const metal::float2x2 sides(float2(across.slope.x, up.slope.x), float2(across.slope.y, up.slope.y));
        const metal::float2x2 pixel(rate * sides[0], rate * sides[1]);
        const float2 at = rate * float2(across.value, up.value) + 0.5F;
        const float2 texel = 1.0F / (rate * size);
        const float unit = stated.z != 0.0F ? stated.z : metal::min(texel.x, texel.y);
        const float widest = footprint_axes(metal::float2x2(pixel[0] * size, pixel[1] * size)).x;
        const float reach = 0.5F * (metal::length(sides[0]) + metal::length(sides[1]));
        const Dual<2> mean = unit * (distances(at, pixel).lane(field_lane_x) - outline);
        const auto inked = [&] {
            constexpr uint side = 4U;
            constexpr float least = 0x1p-9F;
            const Texture_level<Texture> finer{picture, uint(metal::clamp(metal::ceil(metal::log2(widest)) - 3.0F, 0.0F, float(picture.get_num_mip_levels() - 1U)))};
            const float2 whole = float2(texture_extent(finer));
            const float band = reach / float(side);
            const float ink = fold(Steps<side * side>(), 0.0F, [&](const uint index, const float held) {
                const float2 place = (float2(index % side, index / side) + 0.5F) / float(side) - 0.5F;
                return held + metal::saturate(0.5F - unit * (bilinear(finer, (at + pixel * place) * whole).x - outline) / band);
            }) / float(side * side);
            const float variance = mean.variance + band * band;
            const float level = -metal::sqrt(metal::length_squared(mean.slope) / 12.0F + variance) * normal_quantile(metal::clamp(ink, least, 1.0F - least));
            const float distance = ink <= least ? metal::max(level, mean.value) : ink >= 1.0F - least ? metal::min(level, mean.value) : level;
            return with<&Dual<2>::value, &Dual<2>::variance>(mean, distance, variance);
        };
        return widest > 2.0F && metal::abs(mean.value) < 2.0F * reach ? inked() : mean;
    };
    return metal::all(size > 0.0F && stated.xy > 0.0F) ? read() : Dual<2>(INFINITY);
}

// --- [PROGRAM]

struct Shape_frame {
    metal::float3x2 held = metal::float3x2(float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(0.0F));
    uint last MEANING("Step it holds up to, counted from 1") = UINT_MAX;

    auto within(const metal::float3x2 inner) const -> metal::float3x2 {
        const metal::float2x2 turned(inner[0], inner[1]);
        return metal::float3x2(turned * held[0], turned * held[1], turned * held[2] + inner[2]);
    }
};

struct Uncarried {
    friend auto operator*(const float, const Uncarried held) -> Uncarried { return held; }

    friend auto operator+(const Uncarried held, const Uncarried) -> Uncarried { return held; }
};

template <typename Number, typename Pictures = No_pictures>
[[gnu::always_inline]] static inline auto shape_composed(const metal_field_instruction_parameters instruction,
    const Number x,
    const Number y,
    const Shape_sample<Number> top,
    const Shape_sample<Number> below,
    const Pictures pictures = {},
    const Shape_frame place = {}) -> Shape_sample<Number> {
    const float4 first = instruction.first;
    const float4 second = instruction.second;
    const float narrow = metal::min(first.x, first.y);
    const auto drawn = [&](const auto shape) {
        const auto frame = place.within(transform(instruction.frame));
        return shape(x * frame[0].x + y * frame[1].x + frame[2].x, x * frame[0].y + y * frame[1].y + frame[2].y);
    };
    const auto pictured = [&](const Number across, const Number up) {
        const Number inside = pictures(instruction, min(max(across, -first.x), first.x), min(max(up, -first.y), first.y));
        const Number beyond = corner_distance(abs(across) - first.x, abs(up) - first.y);
        return Shape_sample<Number>{inside + max(beyond, 0.0F), first.w > 0.0F ? first.w : INFINITY};
    };
    switch (instruction.operation) {
    case metal_distance_field_code_empty:
        return shape_empty<Number>();
    case metal_distance_field_code_ellipse:
        return drawn(superellipse(first.xy, first.z));
    case metal_distance_field_code_box:
        return drawn(Rounded_rectangle{first.xy, float4(first.z * narrow), first.w});
    case metal_distance_field_code_polygon:
        return drawn(star_polygon(first.xy, first.z, first.w, second.x));
    case metal_distance_field_code_ring:
        return drawn(superellipse_ring(first.xy, first.z, first.w * narrow));
    case metal_distance_field_code_cross:
        return drawn(cross_bars(first.xy, (1.0F - first.z) * narrow, first.w * (1.0F - first.z) * narrow));
    case metal_distance_field_code_heart:
        return drawn(heart(first.xy));
    case metal_distance_field_code_triangle:
        return drawn(triangle(first.xy, first.z, first.w));
    case metal_distance_field_code_capsule:
        return drawn(capsule(first.xy, first.zw, second.x, second.y));
    case metal_distance_field_code_picture:
        return drawn(pictured);
    case metal_distance_field_code_repeated:
    case metal_distance_field_code_placed:
        return top;
    case metal_distance_field_code_inverted:
        return shape_inverted(top);
    case metal_distance_field_code_banded:
        return top.outlined(first.x);
    case metal_distance_field_code_union:
        return shape_union(below, top, first.x);
    case metal_distance_field_code_difference:
        return shape_difference(below, top, first.x);
    case metal_distance_field_code_intersection:
        return shape_intersection(below, top, first.x);
    case metal_distance_field_code_morph:
        return shape_morph(below, top, first.x);
    }
}

static inline auto shape_repeat(const metal_field_instruction_parameters instruction, const Shape_frame outer, const float2 point, const uint step) -> Shape_frame {
    const auto frame = transform(instruction.frame);
    const float4 mirror = instruction.first;
    const float4 counts = instruction.second;
    const shading_symmetry symmetry{uint(counts.x), uint(counts.y), mirror.x, packed_float2(mirror.yz), uint(shading_reversing_flags_none)};
    const Pattern_copy own = repeating(symmetry, metal::float2x2(frame[0], frame[1])).nearest(frame[2], outer.held * float3(point, 1.0F));
    const metal::float3x2 inner(own.inverse[0], own.inverse[1], -(own.inverse * own.origin));
    return {outer.within(inner), metal::min(outer.last, step + uint(counts.z))};
}

template <typename Number>
[[gnu::always_inline]] static inline auto shape_share(const metal_field_instruction_parameters instruction, const Shape_sample<Number> top, const Shape_sample<Number> below) -> Number {
    const float amount = instruction.first.x;
    const auto met = [&]() -> Number {
        const Number lead = below.distance - top.distance;
        return amount > 0.0F ? min(1.0F, max(0.0F, lead * (0.5F / amount) + 0.5F)) : Number(float(primal(lead) > 0.0F));
    };
    return instruction.operation == metal_distance_field_code_union ? met() : Number(instruction.operation == metal_distance_field_code_morph ? amount : 0.0F);
}

template <typename Carried, typename Number>
static inline auto carried_across(const Carried below, const Carried top, const Number share) -> Carried {
    return (1.0F - primal(share)) * below + primal(share) * top;
}

static inline auto carried_across(const Dual<2>& below, const Dual<2>& top, const Dual<2>& share) -> Dual<2> { return below * (1.0F - share) + top * share; }

template <typename Number = float, typename Slots = metal::make_integer_sequence<ushort, metal_field_limit_stack>, typename Carried = Uncarried>
struct Shape_stack;

template <typename Number, ushort... Slot, typename Carried>
struct Shape_stack<Number, metal::integer_sequence<ushort, Slot...>, Carried> {
    metal::array<Shape_sample<Number>, sizeof...(Slot)> samples = {{(void(Slot), shape_empty<Number>())...}};
    metal::array<Carried, sizeof...(Slot)> carried = {};
    metal::array<Shape_frame, metal_field_limit_repeats> frames = {};
    uint passed = 0U;

    template <typename Pictures = No_pictures>
    [[gnu::always_inline]] auto after(const metal_field_instruction_parameters instruction, const Number x, const Number y, const Pictures pictures = {}, const Carried own = {}) const -> Shape_stack {
        constexpr uint most = metal_field_limit_repeats;
        const uint step = passed + 1U;
        const auto outward = [](const metal::array<Shape_frame, most> held) { return collected<most>([&](const uint level) { return level + 1U < most ? held[level + 1U] : Shape_frame{}; }); };
        const auto left = [&] { return unrolled<0, int(most)>(frames, [&](const int, const metal::array<Shape_frame, most> held) { return held[0].last < step ? outward(held) : held; }); };
        const metal::array<Shape_frame, most> open = frames[0].last < step ? left() : frames;
        const auto entered = [&]() __attribute__((always_inline)) -> Shape_stack {
            const Shape_frame nearest = shape_repeat(instruction, open[0], float2(primal(x), primal(y)), step);
            return {samples, carried, collected<most>([&](const uint level) { return level == 0U ? nearest : open[level - 1U]; }), step};
        };
        const auto drawn = [&]() __attribute__((always_inline)) -> Shape_stack {
            const bool leaf = instruction.operation < metal_distance_field_code_placed;
            const bool joins = instruction.operation >= metal_distance_field_code_union;
            const ushort drop = ushort(int(!leaf) + int(joins));
            const Shape_sample<Number> top = shape_composed(instruction, x, y, samples[0], samples[1], pictures, open[0]);
            const Carried brought = leaf ? own : joins ? carried_across(carried[1], carried[0], shape_share(instruction, samples[0], samples[1])) : carried[0];
            return {
                {{(Slot == 0U                        ? top
                    : Slot + drop <= sizeof...(Slot) ? samples[Slot + drop - 1U]
                                                     : shape_empty<Number>())...}},
                {{(Slot == 0U                        ? brought
                    : Slot + drop <= sizeof...(Slot) ? carried[Slot + drop - 1U]
                                                     : Carried{})...}},
                open,
                step
            };
        };
        return instruction.operation == metal_distance_field_code_repeated ? entered() : drawn();
    }
};

template <typename Stack = Shape_stack<>>
struct Shape_walk {
    const device uchar* record;
    Stack stack = {};

    template <typename Number, typename Pictures = No_pictures>
    [[gnu::always_inline]] auto stepped(const Number x, const Number y, const Pictures pictures = {}) const -> Shape_walk {
        return {next_record(record), stack.after(parameters_of<metal_field_instruction_parameters>(record), x, y, pictures)};
    }
};

template <typename Pictures = No_pictures>
struct Shape_program {
    const device uchar* instructions;
    metal_field_program_parameters extent;
    Pictures pictures = {};

    template <typename Slots, typename Number>
    [[gnu::always_inline]] auto walked(const Number x, const Number y) const -> Shape_sample<Number> {
        const auto step = [&](const device uchar* const record, const Shape_stack<Number, Slots> held)
                              __attribute__((always_inline)) { return held.after(parameters_of<metal_field_instruction_parameters>(record), x, y, pictures); };
        return fold_chain<metal_field_limit_instructions>(instructions, extent.count, Shape_stack<Number, Slots>{}, step).samples[0];
    }

    template <typename Number>
    [[gnu::always_inline]] auto operator()(const Number x, const Number y) const -> Shape_sample<Number> {
        return extent.depth <= 2U ? walked<metal::make_integer_sequence<ushort, 2>>(x, y) : walked<metal::make_integer_sequence<ushort, metal_field_limit_stack>>(x, y);
    }
};

Shape_program(const device uchar*, metal_field_program_parameters) -> Shape_program<>;

template <typename Pictures>
Shape_program(const device uchar*, metal_field_program_parameters, Pictures) -> Shape_program<Pictures>;

// --- [COVERAGE]

static inline auto shape_coverage(const float distance, const float band) -> float { return band > 0.0F ? metal::saturate(0.5F - distance / band) : float(distance <= 0.0F); }

template <int N, typename Blend = float>
[[gnu::always_inline]] static inline auto shape_coverage(const Dual<N>& distance, const Blend blend = 0.0F) -> Dual<N> {
    const auto width = length(length(gradient(distance.without_unresolved_variance())), Dual<N>(blend));
    const auto edge = [&] { return smoothstep(-0.5F, 0.5F, -distance / max(width, 0x1p-60F)); };
    return metal::abs(distance.value) > 0.5F * width.value ? Dual<N>(float(distance.value < 0.0F)) : edge();
}

static inline auto shape_coverage(const Shape_sample<float> shape, const float growth, const float band) -> float {
    return Shape_contour{shape.distance, float2(0.0F, 1.0F), shape.width, shape.gap}.grown(growth).area(float2(0.0F, band));
}

template <typename Shape>
[[gnu::always_inline]] static inline auto shape_coverage(const Shape shape, const float2 point, const Shape_bounds bounds, const metal::float2x2 step = metal::float2x2(1.0F)) -> float {
    constexpr uint side = 3U;
    constexpr uint taps = side * side;
    const metal::float2x2 across = metal::transpose(step);
    const float2 pixel(metal::length(across[0]), metal::length(across[1]));
    const float2 inside = metal::max(metal::min(point + 0.5F * pixel, bounds.half_size) - metal::max(point - 0.5F * pixel, -bounds.half_size), 0.0F) / pixel;
    const float2 span = 2.0F * bounds.half_size / pixel;
    const float cut = 0.25F * (1.0F - bounds.filled) * span.x * span.y;
    const float resolved = metal::smoothstep(0.75F, 1.5F, metal::min(span.x, span.y)) * metal::smoothstep(0.0F, 0.1F, cut);
    const float averaged = bounds.filled * inside.x * inside.y;
    const auto drawn = [&]() __attribute__((always_inline)) {
        const float distance = shape_sample(shape, point).distance;
        const float reach = 0.5F * (metal::length(step[0]) + metal::length(step[1]));
        const auto edged = [&]() __attribute__((always_inline)) {
            const float sum = fold(Steps<taps>(), 0.0F, [&](const uint index, const float held) {
                const float2 cell = (float2(uint2(index % side, index / side)) + 0.5F) / float(side) - 0.5F;
                return held + Shape_contour::of(shape, point + step * cell).turned(across).area(float2(1.0F / float(side)));
            });
            return sum / float(taps);
        };
        return metal::abs(distance) >= reach ? float(distance < 0.0F) : edged();
    };
    return resolved > 0.0F ? metal::mix(averaged, drawn(), resolved) : averaged;
}

static inline auto outline_coverage(const float distance, const float width, const float band) -> float {
    const float overlap = 0.5F * (width + band) - metal::abs(distance);
    return band > 0.0F ? metal::saturate(metal::min(width, overlap) / band) : float(width > 0.0F && overlap >= 0.0F);
}

template <int N, typename Width, typename Blend = float>
[[gnu::always_inline]] static inline auto outline_coverage(const Dual<N>& center, const Width width, const Blend blend = 0.0F) -> Dual<N> {
    const Dual<N> radius = 0.5F * Dual<N>(width);
    const auto projected = [](const Dual<N>& field) { return length(gradient(field.without_unresolved_variance())); };
    const auto footprint = length(Dual_vector<3, N>{{{projected(center), projected(radius), Dual<N>(blend)}}});
    const float distance = metal::abs(center.value);
    const float edge = distance - radius.value;
    const auto partial = [&] {
        const Dual<N> span = max(footprint, 0x1p-60F);
        const auto narrow = [&] {
            const auto coordinates = Dual_vector<3, N>{{{center, radius, span}}} * (1.0F / span.value);
            const float2 at = coordinates.value().xy;
            const float area = metal::saturate(at.y * (3.0F - 12.0F * at.x * at.x - 4.0F * at.y * at.y));
            const float2 rate(-24.0F * at.x * at.y, 3.0F - 12.0F * metal::length_squared(at));
            const auto bend = -24.0F * metal::float2x2(at.yx, at);
            const float2 varying = -rate - bend * at;
            const metal::float3x3 curvature(float3(bend[0], varying.x), float3(bend[1], varying.y), float3(varying, metal::dot(at, rate - varying)));
            return composed<3>(Dual<3>(area, float3(rate, -metal::dot(at, rate)), curvature), coordinates);
        };
        return distance + radius.value < 0.5F * footprint.value ? narrow() : smoothstep(-0.5F, 0.5F, (radius - abs(center)) / span);
    };
    return radius.value <= 0.0F || edge > 0.5F * footprint.value ? Dual<N>() : edge < -0.5F * footprint.value ? Dual<N>(1.0F) : partial();
}

static inline auto defocus_fraction(const float distance, const float feather, const float power) -> float {
    const float reach = feather > 0.0F ? metal::saturate(distance / feather) : float(distance > 0.0F);
    return reach > 0.0F ? metal::fast::powr(reach, power) : 0.0F;
}

static inline auto blurred_coverage(const float distance, const float feather) -> float { return normal_survival(distance / metal::max(feather, 0.5F)); }

static inline auto quad_corner(const uint corner) -> float2 { return float2(corner & 1U, corner >> 1U); }

static inline auto segment_corner(const float2 start, const float2 end, const float reach, const float2 side) -> float2 {
    const float2 heading = safe_normalize(end - start);
    const float2 along = metal::any(heading != 0.0F) ? heading : float2(1.0F, 0.0F);
    return metal::mix(start - reach * along, end + reach * along, side.x) + reach * (2.0F * side.y - 1.0F) * float2(-along.y, along.x);
}

// --- [DASHES]

MEANING("Shape drawn once in each turn along an outline. Turns hold the place in them and its change, period the length of one") template <typename Shape>
static inline auto shape_repeated(const Shape shape, const Shape_contour contour, const float3 turns, const float period) -> Shape_contour {
    const float own = turns.x - metal::rint(turns.x);
    const auto drawn = [&](const float turn) { return shape(Dual<2>(period * turn, period * turns.yz), Dual<2>(contour.distance, contour.slope)); };
    return Shape_contour::of(shape_union(drawn(own), drawn(own - metal::copysign(1.0F, own)), 0.0F));
}

static inline auto dashed_outline(const Shape_contour contour, const float3 turns, const float width, const float share, const float roundness, const float pixel = 1.0F) -> float {
    const float period = safe_div(1.0F, metal::length(turns.yz));
    const float length = share * period;
    const float corner = 0.5F * roundness * metal::min(length, width);
    const float resolved = corner > 0.0F ? metal::saturate(metal::min(length, period - length) / pixel - 1.0F) : 0.0F;
    const auto averaged = [&] {
        const float filled = 1.0F - safe_div((4.0F - M_PI_F) * corner * corner, length * width);
        return contour.outlined(width).area(float2(pixel)) * strip_coverage(turns.x, pixel * (metal::abs(turns.y) + metal::abs(turns.z)), filled * share);
    };
    const auto drawn = [&] { return shape_repeated(rounded_box(0.5F * float2(length, width), corner), contour, turns, period).area(float2(pixel)); };
    return resolved > 0.0F ? metal::mix(averaged(), drawn(), resolved) : averaged();
}

// --- [DISCS]

template <typename T>
static inline auto disc_coverage(const T diameter, const float aspect) -> T {
    const float height = metal::abs(aspect);
    const T radius = metal::clamp(diameter, T(0.0F), T(metal::length(float2(1.0F, height))));
    const auto chord = [&](const T distance) { return metal::sqrt(metal::max(radius - distance, T(0.0F)) * (radius + distance)); };
    const T reach = metal::min(radius, T(1.0F));
    const T knee = metal::min(chord(T(height)), reach);
    const auto integrated = [&] {
        const T low = chord(knee);
        const T high = chord(reach);
        const T angle = metal::precise::atan2(low * reach - knee * high, low * high + knee * reach);
        const T area = knee + safe_div(high * reach - low * knee + radius * radius * angle, T(2.0F * height));
        return metal::select(metal::saturate(area), reach, knee >= reach);
    };
    return metal::all(knee >= reach) ? reach : integrated();
}

static inline auto disc_moments(const Dual<2> x, const Dual<2> y) -> Disc_moments {
    constexpr float thinnest = 0x1p-6F;
    const float2 at(x.value, y.value);
    const float2 dx(x.slope.x, y.slope.x);
    const float2 dy(x.slope.y, y.slope.y);
    const float spread = 0.5F * (metal::length_squared(dx) + metal::length_squared(dy));
    const float handed = metal::copysign(1.0F, wedge(dx, dy));
    const bool wide = metal::length_squared(dx) >= metal::length_squared(dy);
    const float2 longer = wide ? dx : dy;
    const float square = metal::max(metal::length_squared(longer), FLT_MIN);
    const float aspect = metal::abs(wedge(dx, dy)) / square;
    const float direction = wide ? handed : -handed;
    const auto turn = [&](const float2 u, const float2 v, const float2 pad) {
        const float2 first = wide ? u : u + pad;
        const float2 last = wide ? v + pad : v;
        return handed > 0.0F ? metal::float2x2(first, last) : metal::float2x2(last, first);
    };
    const auto transverse = [&](const float2 edge) { return direction * float2(-edge.y, edge.x); };
    const float pad = metal::max(thinnest - aspect, 0.0F);
    const metal::float2x2 turned = turn(dx, dy, pad * transverse(longer));
    const auto change = [&](const int axis) {
        const float2 u(x.curvature[axis].x, y.curvature[axis].x);
        const float2 v(x.curvature[axis].y, y.curvature[axis].y);
        const float2 lengthwise = wide ? u : v;
        const float rate = (handed * (wedge(u, dy) + wedge(dx, v)) - aspect * 2.0F * metal::dot(longer, lengthwise)) / square;
        return turn(u, v, pad > 0.0F ? pad * transverse(lengthwise) - rate * transverse(longer) : float2(0.0F));
    };
    const metal::float2x2 horizontal = change(0);
    const metal::float2x2 vertical = change(1);
    const Disc_moments none{float4(0.0F), metal::float2x4(0.0F), spread};
    const auto corner = [](const uint index) { return float2(((index + 1U) >> 1U) & 1U, (index >> 1U) & 1U) - 0.5F; };
    const auto triangle = [&](const float2 u, const float2 v) {
        const float doubled = wedge(u, v);
        const float2 offset = doubled * (u + v) / 6.0F;
        const float area = 0.5F * doubled;
        const float second = metal::length_squared(at) * area + 2.0F * metal::dot(at, offset) + doubled * (metal::dot(u, u + v) + metal::length_squared(v)) / 12.0F;
        return float4(area, at * area + offset, second);
    };
    const auto arc = [&](const float2 a, const float2 b) {
        constexpr float narrow = 0.25F;
        const float2 from = safe_normalize(a);
        const float2 to = safe_normalize(b);
        const float2 normal(to.y - from.y, from.x - to.x);
        const float angle = metal::precise::atan2(wedge(from, to), metal::dot(from, to));
        const float squared = angle * angle;
        const float sine = metal::sin(angle);
        const float2 remainder = squared * (float2(1.0F, 11.0F) / 10080.0F - squared * float2(1.0F, 43.0F) / 725760.0F);
        const float2 segment = metal::abs(angle) < narrow ? angle * squared * (1.0F / 12.0F + squared * (remainder - 1.0F / float2(240.0F, 80.0F)))
                                                          : float2(0.5F * (angle - sine), 0.25F * angle - sine * (2.0F + metal::cos(angle)) / 12.0F);
        return triangle(from - at, to - at) + float4(segment.x, normal * metal::length_squared(normal) / 12.0F, segment.y);
    };
    const auto walked = [&](const uint index, const Disc_moments sum) {
        const float2 origin = corner(index);
        const float2 step = corner(index + 1U) - origin;
        const float2 start = turned * origin;
        const float2 edge = turned * step;
        const float2 a = at + start;
        const float2 b = a + edge;
        const float squared = metal::length_squared(edge);
        const float middle = -metal::dot(a, edge) / squared;
        const float miss = wedge(a, edge);
        const float half_chord = metal::sqrt(metal::max(squared - miss * miss, 0.0F)) / squared;
        const float first = metal::saturate(middle - half_chord);
        const float last = metal::saturate(middle + half_chord);
        const float2 enter = start + first * edge;
        const float2 leave = start + last * edge;
        const auto crossed = [&] {
            const float4 piece = (first > 0.0F ? arc(a, at + enter) : float4(0.0F)) + triangle(enter, leave) + (last < 1.0F ? arc(at + leave, b) : float4(0.0F));
            const float2 midpoint = at + 0.5F * (enter + leave);
            const float2 chord = (last - first) * edge;
            const float4 average(1.0F, midpoint, metal::length_squared(midpoint) + metal::length_squared(chord) / 12.0F);
            const float4 tilt = float4(0.0F, chord, 2.0F * metal::dot(midpoint, chord)) / 12.0F;
            const auto flux = [&](const float2 shift, const metal::float2x2 bend) {
                const float2 drift = bend * step;
                const float2 motion = shift + bend * origin + 0.5F * (first + last) * drift;
                return average * wedge(motion, chord) + tilt * ((last - first) * wedge(drift, chord));
            };
            return Disc_moments{sum.integral + piece, sum.slope + metal::float2x4(flux(dx, horizontal), flux(dy, vertical)), spread};
        };
        return last > first ? crossed() : Disc_moments{sum.integral + arc(a, b), sum.slope, spread};
    };
    const float reach = 0.5F * (metal::length(turned[0]) + metal::length(turned[1]));
    const float distance = metal::length(at);
    const float extent = metal::determinant(turned);
    const auto normalized = [&](const Disc_moments sum) {
        const float scale = 1.0F / extent;
        const float4 mean = sum.integral * scale;
        const auto rate = [&](const metal::float2x2 bend, const float4 flux) {
            const float4 derivative = (flux - mean * (wedge(bend[0], turned[1]) + wedge(turned[0], bend[1]))) * scale;
            return float4(mean.x > 0.0F && mean.x < 1.0F ? derivative.x : 0.0F, derivative.yz, derivative.w);
        };
        return Disc_moments{float4(metal::saturate(mean.x), mean.yz, mean.w), metal::float2x4(rate(horizontal, sum.slope[0]), rate(vertical, sum.slope[1])), spread};
    };
    const auto cut = [&] {
        const Disc_moments sum = fold(Steps<4>(), none, walked);
        return normalized(sum);
    };
    const auto whole = [&] {
        const float2 rate = 2.0F * (x.value * x.slope + y.value * y.slope) + (x.curvature * x.slope + y.curvature * y.slope) / 6.0F;
        return Disc_moments{float4(1.0F, at, metal::length_squared(at) + spread / 6.0F), metal::float2x4(float4(0.0F, dx, rate.x), float4(0.0F, dy, rate.y)), spread};
    };
    const float2 nearest = 0.5F * extent - metal::abs(float2(wedge(at, turned[0]), wedge(at, turned[1]))) - float2(metal::length(turned[0]), metal::length(turned[1]));
    const auto inside = [&] { return normalized({float4(M_PI_F, 0.0F, 0.0F, 0.5F * M_PI_F), metal::float2x4(0.0F), spread}); };
    return distance >= 1.0F + reach ? none : distance <= 1.0F - reach ? whole() : metal::all(nearest >= 0.0F) ? inside() : cut();
}

static inline auto disc_moments(const float2 at, const float2 dx, const float2 dy) -> Disc_moments { return disc_moments(Dual<2>(at.x, float2(dx.x, dy.x)), Dual<2>(at.y, float2(dx.y, dy.y))); }

static inline auto soft_disc_share(const float softness) -> float {
    constexpr float smoothstep_square = 0.3F;
    return 1.0F - softness * (1.0F - smoothstep_square * softness);
}

static inline auto soft_disc_coverage(const float radius, const float2 offset, const float softness, const float2 footprint) -> float {
    const float width = softness * radius;
    const float resolved = metal::saturate(width / metal::max(footprint.x, footprint.y) - 1.0F);
    const float distance = metal::length(offset);
    const auto hard = [&] {
        const float mean = radius * metal::sqrt(soft_disc_share(softness));
        return mean > 0.0F ? disc_moments(offset / mean, float2(footprint.x / mean, 0.0F), float2(0.0F, footprint.y / mean)).covered().value : 0.0F;
    };
    const float soft = resolved > 0.0F ? 1.0F - metal::smoothstep(radius - width, radius, distance) : 0.0F;
    return resolved < 1.0F ? metal::mix(hard(), soft, resolved) : soft;
}

// --- [SIDES]

static inline auto varying_direction(const float2 direction, const Dual<2> turn) -> Dual_vector<2, 2> {
    return {{{turn.mapped(direction.x, -direction.y, -direction.x), turn.mapped(direction.y, direction.x, -direction.y)}}};
}

static inline auto outline_side(const float3 from, const float2 to, const float2 point, const uint index) -> Outline_side {
    const float2 chord = to - from.xy;
    const float2 offset = point - from.xy;
    const float span = metal::length(chord);
    const float2 heading = safe_div(chord, float2(span));
    const float2 facing(heading.y, -heading.x);
    const float bulge = from.z;
    const auto straight = [&] {
        const float2 nearest = offset - heading * metal::clamp(metal::dot(offset, heading), 0.0F, span);
        return Outline_side{metal::length(nearest), metal::dot(offset, facing), facing, 0.0F, nearest, false, index};
    };
    const auto arced = [&] {
        const float side = metal::copysign(1.0F, bulge);
        const float squared = bulge * bulge;
        const float radius = span * (1.0F + squared) / (4.0F * metal::abs(bulge));
        const float shift = span * (1.0F - squared) / (4.0F * bulge);
        const float2 spoke = offset - 0.5F * chord + facing * shift;
        const float distance = metal::max(metal::length(spoke), FLT_MIN);
        const float level = (metal::dot(offset, offset - chord) + 2.0F * shift * metal::dot(offset, facing)) / (distance + radius);
        const float2 outward = spoke / distance;
        const bool facing_arc = metal::dot(outward, facing) * side * (1.0F + squared) >= 1.0F - squared;
        const float2 nearest = facing_arc ? level * outward : metal::dot(offset, heading) < 0.5F * span ? offset : point - to;
        return Outline_side{metal::length(nearest), side * level, side * outward, side / distance, nearest, level < 0.0F && metal::dot(offset, facing) * side > 0.0F, index};
    };
    return span > 0.0F ? bulge == 0.0F ? straight() : arced() : Outline_side{};
}

static inline auto curve_side_turn(const float bulge) -> float { return 4.0F * metal::atan(bulge); }

static inline auto curve_side_length(const float2 chord, const float bulge) -> float {
    const float span = metal::length(chord);
    return bulge != 0.0F ? span * (1.0F + bulge * bulge) * metal::atan(bulge) / bulge : span;
}

MEANING("Way along a side to the place beside a point, below 0 before its start") static inline auto curve_side_along(const Outline_side side, const float3 from, const float2 to, const float2 point)
    -> float {
    const float2 chord = to - from.xy;
    const auto arced = [&] {
        const float2 middle(chord.y, -chord.x);
        const float angle = metal::precise::atan2(wedge(middle, side.normal), metal::dot(middle, side.normal));
        return curve_side_length(chord, from.z) * (0.5F + angle / curve_side_turn(from.z));
    };
    return from.z != 0.0F ? arced() : metal::dot(point - from.xy, safe_normalize(chord));
}

static inline auto curve_side_along(const Outline_side side, const float3 from, const float2 to, const Surface_location at) -> Dual<2> {
    const float2 chord = to - from.xy;
    const float bulge = from.z;
    const auto arced = [&] { return side.turning(at) * (metal::length(chord) * (1.0F + bulge * bulge) / (4.0F * bulge)); };
    const auto straight = [&] { return plane_axis({at.point - float3(from.xy, 0.0F), at.dx, at.dy}, safe_normalize(chord)); };
    return with<&Dual<2>::value>(bulge != 0.0F ? arced() : straight(), curve_side_along(side, from, to, at.point.xy));
}

// --- [CLOSED_OUTLINES]

inline auto Closed_outline::extended(const float3 next, const float2 point, const uint index) const -> Closed_outline {
    const Outline_side side = outline_side(last, next.xy, point, index);
    const bool crossed = (last.y > point.y) != (next.y > point.y) && point.x < last.x + (point.y - last.y) * (next.x - last.x) / (next.y - last.y);
    const bool nearer = side.reach < first.reach;
    return {nearer ? side : first, nearer ? first : side.reach < second.reach ? side : second, next, (inside != crossed) != side.beyond};
}

template <uint Most, typename Corner>
inline auto Closed_outline::traced(const Steps<Most> corners, const Corner corner, const float2 point) -> Closed_outline {
    const Closed_outline start{{}, {}, corners.count > 0U ? corner(corners.count - 1U) : float3(0.0F), false};
    return fold(corners, start, [&](const uint index, const Closed_outline held) { return held.extended(corner(index), point, index); });
}

template <uint Most, typename Corner, typename Ring>
inline auto Closed_outline::traced(const Steps<Most> corners, const Corner corner, const Ring ring, const float2 point) -> Closed_outline {
    struct Lines {
        Closed_outline outline;
        uint first;
        uint ring;
    };

    const auto passed = [&](const uint index, const Lines held) {
        const uint own = ring(index);
        const bool opens = index == 0U || own != held.ring;
        const uint opening = opens ? index : held.first;
        const Closed_outline line = opens ? with<&Closed_outline::last>(held.outline, corner(index)) : held.outline.extended(corner(index), point, index);
        const bool closes = index + 1U >= corners.count || ring(index + 1U) != own;
        return Lines{closes ? line.extended(corner(opening), point, opening) : line, opening, own};
    };
    return fold(corners, Lines{{}, 0U, 0U}, passed).outline;
}

inline auto Closed_outline::side() const -> Outline_side {
    const float sign = inside ? -1.0F : 1.0F;
    const bool at_corner = first.reach > metal::abs(first.level) + FLT_EPSILON * first.reach;
    return with<&Outline_side::level, &Outline_side::normal, &Outline_side::bend>(
        first, sign * first.reach, first.reach > 0.0F ? first.nearest * (sign / first.reach) : first.normal, at_corner ? sign / first.reach : first.bend);
}

template <typename Inset>
[[gnu::always_inline]] inline auto Closed_outline::corner(const Surface_location at, const uint count, const Inset inset) const -> Outline_corner {
    const Dual<2> turn = first.turning(at);
    const Dual<2> shift = inset(varying_direction(first.normal, turn));
    const float ahead = (first.index + 1U) % count == second.index ? 1.0F : (second.index + 1U) % count == first.index ? -1.0F : 0.0F;
    const float sine = wedge(first.normal, second.normal);
    const auto cornered = [&] {
        const Dual<2> next = second.turning(at);
        const Dual<2> angle = next - turn;
        const float alignment = metal::clamp(metal::dot(first.normal, second.normal), -1.0F, 1.0F);
        const Dual<2> cosine = angle.mapped(alignment, -sine, -alignment);
        const Dual<2> span = abs(angle.mapped(sine, alignment, -sine));
        const Dual<2> tangent = alignment > 0.0F ? span / (1.0F + cosine) : (1.0F - cosine) / span;
        const Dual<2> x = first.measured(at) + shift;
        const Dual<2> y = second.measured(at) + inset(varying_direction(second.normal, next));
        const Dual<2> across = max(x, y);
        const Dual<2> along = ((x.value >= y.value ? y : x) - cosine * across) / span;
        return Outline_corner{across, along, tangent, ahead > 0.0F ? first.index : second.index};
    };
    return ahead * sine > metal::sqrt(FLT_EPSILON) ? cornered() : Outline_corner{.across = distance(at) + shift};
}

// --- [SHAPE_FIELDS]

template <typename Read>
[[gnu::always_inline]] inline auto field_shape::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto offset = place_duals(place(read.placed(at, place.basis)));
    const Steps<metal_field_limit_instructions> count(figures.count);
    const auto rows = read.rows(figures);
    const auto pictures = [traced = read.picture(picture, 0.0F)](const metal_field_instruction_parameters step, const Dual<2>& across, const Dual<2>& up)
                              __attribute__((always_inline)) { return picture_distance(traced, step, across, up); };
    const auto seen = [](const Dual<2>& distance, const Shape_contour contour, const Dual<2>& carried) {
        return Field_sample(distance, carried, Dual<2>(contour.width), Dual<2>(contour.area(float2(float(metal::any(contour.slope != 0.0F))))));
    };
    const auto programmed = [&]<typename Slots>(const Slots) __attribute__((always_inline)) {
        const auto held = fold(count, Shape_stack<Dual<2>, Slots, Dual<2>>{}, [&](const uint index, const Shape_stack<Dual<2>, Slots, Dual<2>> stack) __attribute__((always_inline)) {
            return stack.after(rows[index].shape, offset[0], offset[1], pictures, Dual<2>(rows[index].carried));
        });
        return seen(held.samples[0].distance, Shape_contour::of(held.samples[0]), held.carried[0]);
    };
    const auto listed = [&] {
        const auto found = fold(count, Shape_join<Dual<2>>{joined, Dual<2>()}, [&](const uint index, const Shape_join<Dual<2>> held) __attribute__((always_inline)) {
            const auto drawn = Shape_stack<Dual<2>, metal::make_integer_sequence<ushort, 2>>{}.after(rows[index].shape, offset[0], offset[1], pictures).samples[0];
            return held.joined(Shape_contour::of(drawn), Dual<2>(rows[index].carried));
        });
        const Shape_contour contour = found.contour();
        return seen(Dual<2>(contour.distance, contour.slope, metal::float2x2(0.0F), contour.variance), contour, found.mixed());
    };
    const auto drawn = [&] {
        return depth == 0U && figures.count > 1U ? listed()
               : depth <= 2U                     ? programmed(metal::make_integer_sequence<ushort, 2>{})
                                                 : programmed(metal::make_integer_sequence<ushort, metal_field_limit_stack>{});
    };
    return figures.count != 0U ? drawn() : Field_sample(float4(INFINITY, 0.0F, 0.0F, 0.0F));
}

// --- [TOUCHES]

template <typename Read>
[[gnu::always_inline]] inline auto field_touches::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Answered_touches {
        Dual<2> ring;
        Dual<2> light;
        Dual<2> nearest;
        float since;
    };

    const Field_site now = read.timed(at, clock);
    const auto offset = place_duals(read.placed(at, basis));
    const auto rows = read.rows(touches);
    const auto fallen = [](const Dual<2> passed, const float length_there) { return length_there > 0.0F ? exp(-passed / length_there) : Dual<2>(1.0F); };
    const auto answered = [&](const uint index, const Answered_touches held) {
        const field_touch touch = rows[index];
        const Dual<2> distance = length(offset - float3(touch.place));
        const float elapsed = now.time - touch.began;
        const auto spread = [&] {
            const Dual<2> since = speed > 0.0F ? elapsed - distance / speed : Dual<2>(elapsed);
            const float rising = metal::max(attack, metal::length(since.slope));
            const Dual<2> risen = rising > 0.0F ? smoothstep(0.0F, rising, since) : Dual<2>(1.0F);
            const Dual<2> lasting = max(since - attack, 0.0F);
            const auto waved = [&] {
                const Dual<2> turns = since * (speed / wavelength);
                const float2 seen = metal::max(sinc(turns.slope), 0.0F);
                const float angle = 2.0F * turns.value;
                const float kept = seen.x * seen.y;
                const float sine = metal::sinpi(angle);
                const Dual<2> wave = turns.mapped(kept * sine, kept * math_tau * metal::cospi(angle), -kept * math_tau * math_tau * sine);
                return beyond_slope(with<&Dual<2>::variance>(wave, 0.5F * (1.0F - kept * kept)));
            };
            const Dual<2> wave = wavelength > 0.0F && speed > 0.0F ? waved() : Dual<2>(1.0F);
            return since.value > 0.0F ? risen * fallen(lasting, decay) * fallen(distance, fading) * wave * touch.strength : Dual<2>();
        };
        const auto lit = [&] {
            const float up = attack > 0.0F ? metal::smoothstep(0.0F, attack, elapsed) : 1.0F;
            const float lifted = metal::max(now.time - touch.ended, 0.0F);
            const float left = lifted > 0.0F ? (decay > 0.0F ? metal::exp(-lifted / decay) : 0.0F) : 1.0F;
            const Dual<2> near = max(1.0F - squared(distance / glow), 0.0F);
            return near * near * (up * left * touch.strength);
        };
        const Dual<2> light = glow > 0.0F && distance.value < glow ? max(held.light, lit()) : held.light;
        const bool closer = distance.value < held.nearest.value;
        return elapsed >= 0.0F ? Answered_touches{held.ring + spread(), light, select(held.nearest, distance, closer), metal::select(held.since, elapsed, closer)} : held;
    };
    const Answered_touches found = fold(Steps<field_rows_limit>(touches.count), Answered_touches{Dual<2>(), Dual<2>(), Dual<2>(INFINITY), INFINITY}, answered);
    return Field_sample(found.ring, found.light, found.nearest, Dual<2>(found.since));
}

#endif
