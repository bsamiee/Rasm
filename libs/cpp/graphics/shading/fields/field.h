#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#else
#include <stddef.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { field_places = 4, field_steps_limit = 32, field_controls_limit = 256, field_alignment = 16, field_form_constant = 41, field_rows_limit = 1U << 16U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LISTS]

#ifdef __METAL_VERSION__
#define ROWS_OF(record) const device record*
#else
#define ROWS_OF(record) const record* _Nullable
#endif

#define ROWS(record) \
    typedef struct SLOT(rows) record##_rows { \
        ROWS_OF(record) first; \
        uint32_t count; \
        uint32_t offset; \
    } record##_rows

// --- [CHAINS]

typedef enum __attribute__((enum_extensibility(closed))) field_chain_form : uint32_t {
    field_chain_form_any MEANING("Fields of every kind, each reading results of those before it"),
    field_chain_form_none MEANING("Nothing varies"),
    field_chain_form_mask MEANING("One picture whose value every control takes along a straight line, so that one read answers them all")
} field_chain_form;

typedef struct field_chain_header {
    uint32_t bytes MEANING("Length of the chain, this header included");
    uint32_t steps MEANING("Steps after this header, each reading results of those before it");
    uint32_t pictures MEANING("Picture slots its steps read, counted from 1");
    field_chain_form form MEANING("What a kernel built for this chain alone has to hold");
} field_chain_header;

typedef enum __attribute__((flag_enum)) field_step_flags : uint8_t {
    field_step_flags_none = 0U,
    field_step_flags_linked MEANING("The first two fields it reads vary with one source, so what a pixel hides of them is shared") = 1U << 0U,
    field_step_flags_piece MEANING("Read once, in the middle of the piece and over its size, for a control that lays a pattern out") = 1U << 1U,
    field_step_flags_whole MEANING("Read once, in the middle of all it is laid on and over its size") = 1U << 2U
} field_step_flags;

typedef struct field_step {
    uint32_t stride MEANING("Bytes from this step to the next");
    uint16_t type MEANING("Place of its record in the list of types the evaluator is given");
    uint8_t place MEANING("Live place its result takes, field_places where no later step reads it");
    field_step_flags flags;
    uint16_t own MEANING("Controls of its own record that follow results held in live places");
    uint16_t followers MEANING("Controls of the caller's record that follow its result");
    uint32_t result MEANING("Place of its result among those the caller reads, counted from 1, 0 where controls alone read it");
} field_step;

static_assert(sizeof(field_chain_header) == 16U && alignof(field_chain_header) == 4U);
static_assert(sizeof(field_step) == 16U && alignof(field_step) == 4U && __builtin_offsetof(field_step, flags) == 7U && __builtin_offsetof(field_step, own) == 8U);

#ifdef __METAL_VERSION__

// --- [SITES]

struct Field_site {
    float3 point;
    float3 dx;
    float3 dy;
    float outward;
    metal::array<metal::packed_float3, 2> sides;
    metal::float3x3 curvature;
    float time;
    float shutter;

    explicit Field_site(const Surface_location at, const float now = 0.0F, const float open = 0.0F)
        : point(at.point), dx(at.dx), dy(at.dy), outward(at.outward), sides(at.sides), curvature(at.curvature), time(now), shutter(open) {}

    auto location() const -> Surface_location { return {point, dx, dy, outward, sides, curvature}; }

    MEANING("Length after which its place repeats along each of its own axes, 0 where no side of the tile runs along one") auto period() const -> float3 {
        const auto alone = [](const float3 side) {
            constexpr float straight = 0x1p-12F;
            const float3 size = metal::abs(side);
            const float whole = metal::max3(size.x, size.y, size.z);
            const bool along = size.x + size.y + size.z - whole <= straight * whole;
            return metal::select(float3(0.0F), size, size == whole && bool3(along));
        };
        return metal::max(alone(sides[0]), alone(sides[1]));
    }
};

#endif

// --- [PLACES]

typedef enum __attribute__((enum_extensibility(closed))) field_basis : uint32_t {
    field_basis_site MEANING("Where the point lies in the work"),
    field_basis_stock MEANING("Where it lies in the body its piece was cut from, so a mark runs through a cut and turns with the piece"),
    field_basis_piece MEANING("From the middle of its piece, along the axes of the piece"),
    field_basis_frame MEANING("Share of the whole picture, view or tile, 0 at its top left corner and 1 at its far edges"),
    field_basis_side MEANING("From the middle of the whole picture, view or tile, in shares of its shorter side")
} field_basis;

typedef struct field_placement {
    field_basis basis;
    packed_float3 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place the field is laid at, in the lengths of its basis") SUBJECT(pattern);
    packed_float3 turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading in the plane, tilt out of it, then spin about its own axis") USUAL(-3.1415927F, 3.1415927F) SUBJECT(pattern);
#ifdef __METAL_VERSION__
    auto operator()(Field_site at) const -> Field_site;
#endif
} field_placement;

static_assert(sizeof(field_placement) == 28U && alignof(field_placement) == 4U && __builtin_offsetof(field_placement, turn) == 16U);

// --- [SAMPLES]

typedef enum __attribute__((enum_extensibility(closed))) field_lane : uint32_t {
    field_lane_x,
    field_lane_y,
    field_lane_z,
    field_lane_w,
    field_lane_each MEANING("Each lane of the control follows the lane of its own number"),
    field_lane_luminance MEANING("Rec.709 luminance of the first three")
} field_lane;

#ifndef __METAL_VERSION__

// --- [ROWS]

typedef struct field_made {
    size_t bytes MEANING("Length of the rows");
    uint32_t reason MEANING("Why they cannot be made, by the enum its package states, 0 where they can");
    uint32_t entry MEANING("Entry of the author's list the reason concerns");
    uint32_t part MEANING("Side, corner or member of that entry");
    uint32_t reserved;
} field_made;

#else

struct Field_sample {
    float4 value = 0.0F;
    float4 variance MEANING("What a pixel hides of it beyond the change its slope states") = 0.0F;
    metal::float2x4 slope = metal::float2x4(0.0F);
    metal::float2x2 curvature = metal::float2x2(0.0F);
    metal::float2x2 slope_covariance = metal::float2x2(0.0F);

    Field_sample() = default;

    explicit Field_sample(const float4 lanes, const metal::float2x4 rates = metal::float2x4(0.0F), const float4 hidden = 0.0F)
        : value(lanes), variance(hidden), slope(rates) {}

    Field_sample(const Dual<2> alone)
        : value(alone.value), variance(alone.variance), slope(float4(alone.slope.x), float4(alone.slope.y)), curvature(alone.curvature), slope_covariance(alone.slope_covariance) {}

    Field_sample(const Dual<2> x, const Dual<2> y, const Dual<2> z = Dual<2>(), const Dual<2> w = Dual<2>())
        : value(x.value, y.value, z.value, w.value),
          variance(x.variance, y.variance, z.variance, w.variance),
          slope(float4(x.slope.x, y.slope.x, z.slope.x, w.slope.x), float4(x.slope.y, y.slope.y, z.slope.y, w.slope.y)),
          curvature(x.curvature),
          slope_covariance(x.slope_covariance) {}

    auto routed(const field_lane named) const -> Field_sample { return named == field_lane_each ? *this : Field_sample(lane(named)); }

    auto lane(const field_lane named) const -> Dual<2> {
        const float4 weights = named == field_lane_luminance ? float4(luminance_weights(), 0.0F) : float4(uint4(0U, 1U, 2U, 3U) == uint(named));
        const float shape = float(named == field_lane_x);
        return {metal::dot(value, weights), weights * slope, curvature * shape, metal::dot(variance, weights * weights), slope_covariance * shape};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

static inline auto attitude_of(const float3 turn) -> float4 {
    const float3 half_turn = 0.5F * turn;
    const float2 tilt = bearing(half_turn.y);
    return float4(tilt.y * bearing(half_turn.x - half_turn.z), tilt.x * bearing(half_turn.x + half_turn.z).yx);
}

static inline auto place_duals(const Field_site at) -> Dual_vector<3, 2> {
    return Dual_vector<3, 2>::made([&](const int axis) { return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis])); });
}

inline auto field_placement::operator()(const Field_site at) const -> Field_site {
    const Field_site moved = with<&Field_site::point>(at, at.point - float3(origin));
    const auto turned = [&] {
        const float4 attitude = attitude_of(turn);
        const float4 back(-attitude.xyz, attitude.w);
        const metal::float3x3 axes(rotated(back, float3(1.0F, 0.0F, 0.0F)), rotated(back, float3(0.0F, 1.0F, 0.0F)), rotated(back, float3(0.0F, 0.0F, 1.0F)));
        return Field_site(axes * moved.location(), at.time, at.shutter);
    };
    return metal::any(float3(turn) != 0.0F) ? turned() : moved;
}

// --- [SAMPLES]

static inline auto beyond_slope(const Dual<2> whole) -> Dual<2> { return with<&Dual<2>::variance>(whole, metal::fdim(whole.variance, metal::length_squared(whole.slope) / 12.0F)); }

static inline auto beyond_slope(const Field_sample whole) -> Field_sample {
    return with<&Field_sample::variance>(whole, metal::fdim(whole.variance, (whole.slope[0] * whole.slope[0] + whole.slope[1] * whole.slope[1]) / 12.0F));
}

// --- [LISTS]

template <auto Name, typename Rows, typename Share, typename Rank>
static inline auto row_drawn(const Rows rows, const Share share_of, const Rank rank) -> uint {
    struct Nearest {
        float wait;
        uint index;
    };

    const auto sooner = [&](const uint index, const Nearest held) {
        const float share = share_of(index);
        const float wait = -metal::log(rank(rows.first[index].*Name)) / share;
        return share > 0.0F && wait < held.wait ? Nearest{wait, index} : held;
    };
    return fold(Steps<field_rows_limit>(rows.count), Nearest{INFINITY, 0U}, sooner).index;
}

template <auto Share, auto Name, typename Rows, typename Rank>
static inline auto row_drawn(const Rows rows, const Rank rank) -> uint {
    return row_drawn<Name>(rows, [&](const uint index) { return float(rows.first[index].*Share); }, rank);
}

template <typename Rows>
static inline auto row_at(const Rows rows, const uint entry) {
    const auto found = [&] { return rows.first[entry - 1U]; };
    return entry - 1U < rows.count ? found() : decltype(found()){};
}

MEANING("Number of the first row that fits, the count where none does") template <typename Rows, typename Fits>
static inline auto row_where(const Rows rows, const Fits fits) -> uint {
    return fold(Steps<field_rows_limit>(rows.count), 0U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return !fits(held); });
}

template <auto Name, typename Rows>
static inline auto row_named(const Rows rows, const uint name) -> uint {
    return row_where(rows, [&](const uint held) { return rows.first[held].*Name == name; });
}

// --- [CHAINS]

template <uint Most, typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_chain(const device uchar* const first, const uint count, const State start, const Step step) -> State {
    struct Walk {
        const device uchar* record;
        State state;
    };

    return fold(Steps<Most>(count), Walk{first, start}, [&](const uint, const Walk held) __attribute__((always_inline)) {
        return Walk{next_record(held.record), step(held.record, held.state)};
    }).state;
}

#endif
