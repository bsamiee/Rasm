#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_board_marks {
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between marks along a board and across it, 0 for none") USUAL(0.01F, 0.6F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of one") USUAL(0.001F, 0.05F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the edge of a board to the middle of the first one") USUAL(0.01F, 0.1F);
#ifdef __METAL_VERSION__
    auto nearest(const Surface_state board) const -> struct Board_mark;
#endif
} material_board_marks;

#ifdef __METAL_VERSION__

struct Board_mark {
    Dual<2> distance = INFINITY;
    Dual<2> cover;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_board_marks::nearest(const Surface_state board) const -> Board_mark {
    const auto placed = [&] {
        const float2 pitch(spacing);
        const float2 last = metal::max(metal::floor((float3(board.unit.half_extent).xy - margin) / pitch * 2.0F), 0.0F);
        const float2 parity = metal::fract(0.5F * last);
        const auto axis = [&](const int lane) {
            const Dual<2> along = plane_axis(board.unit.within, float2(lane == 0, lane == 1)) / pitch[lane];
            const float middle = metal::clamp(metal::rint(along.value - parity[lane]) + parity[lane], -0.5F * last[lane], 0.5F * last[lane]);
            return Dual_vector<2, 2>{{{(along - middle) * pitch[lane], Dual<2>(middle)}}};
        };
        const auto x = axis(0);
        const auto y = axis(1);
        const Dual<2> distance = length(x[0], y[0]) - radius;
        const Dual<2> seen = frequency_clamp(2.0F * length(gradient(distance.without_unresolved_variance())) / metal::min(pitch.x, pitch.y));
        const float mean = metal::min(M_PI_F * radius * radius / (pitch.x * pitch.y), 1.0F);
        return Board_mark{distance, shape_coverage(distance) * seen + mean * (1.0F - seen), hashed(int4(int2(2.0F * float2(x[1].value, y[1].value)), 0, 0), board.element).x};
    };
    return metal::all(float2(spacing) > 0.0F) && radius > 0.0F ? placed() : Board_mark{};
}

#endif
