#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "response.h"
#include "sample.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) field_reach : uint32_t {
    field_reach_texel,
    field_reach_piece MEANING("Once for a whole piece, at its middle and over its size"),
    field_reach_element MEANING("Once for each element of a scatter, at its place"),
    field_reach_strand MEANING("Along a strand, by the distance from its start")
} field_reach;

typedef struct field_control {
    field_response response;
    uint32_t field MEANING("Field followed, counted from 1");
    field_lane lane;
    field_reach reach;
    uint32_t offset MEANING("Place of the control in its record, or in the row that holds it");
    uint32_t lanes;
    parameter_scalar scalar;
    uint32_t rows MEANING("Place in the record of the list the control lies in, counted from 1, 0 for the record itself");
    uint32_t row;
#ifdef __METAL_VERSION__
    template <typename Knots>
    auto operator()(Field_sample followed, Knots knots, float moved = 0.0F) const -> float4;
    template <typename Knots>
    auto hidden(Field_sample followed, Knots knots) const -> float;
    auto store(float4 answer, thread uchar* record) const -> void;
#endif
} field_control;

static_assert(sizeof(field_control) == 56U && alignof(field_control) == 8U && __builtin_offsetof(field_control, offset) == 36U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Knots>
inline auto field_control::operator()(const Field_sample followed, const Knots knots, const float moved) const -> float4 {
    const auto answer = [&](const field_lane named) {
        const Dual<2> level = followed.lane(named);
        const uint count = response.knots.count;
        const float at = level.value + moved;
        return count == 0U ? float4(at) : answered(knots, count, response.blend, at, level.variance + metal::length_squared(level.slope) / 12.0F).level;
    };
    return lane == field_lane_each ? float4(answer(field_lane_x).x, answer(field_lane_y).y, answer(field_lane_z).z, answer(field_lane_w).w) : answer(lane);
}

template <typename Knots>
inline auto field_control::hidden(const Field_sample followed, const Knots knots) const -> float {
    const Dual<2> level = followed.lane(lane == field_lane_each ? field_lane_x : lane);
    const float spread = level.variance + metal::length_squared(level.slope) / 12.0F;
    return response.knots.count == 0U ? spread : answered(knots, response.knots.count, response.blend, level.value, spread).variance.x;
}

inline auto field_control::store(const float4 answer, thread uchar* const record) const -> void {
    const auto words = [&]() -> uint4 {
        switch (scalar) {
        case parameter_scalar_float32:
            return as_type<uint4>(answer);
        case parameter_scalar_int32:
            return as_type<uint4>(int4(metal::rint(answer)));
        case parameter_scalar_uint32:
        case parameter_scalar_uint16:
        case parameter_scalar_uint8:
            return uint4(metal::rint(answer));
        }
    }();
    const uint size = parameter_scalar_size(scalar);
    each(Steps<4U>(lanes), [&](const uint index) {
        const auto word = as_type<uchar4>(words[index]);
        each(Steps<sizeof(uint)>(size), [&](const uint part) { record[offset + index * size + part] = word[part]; });
    });
}

#endif
