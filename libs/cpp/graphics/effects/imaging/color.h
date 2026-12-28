#pragma once

#include "graphics/imaging/color/program.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_grade {
    uint32_t count PARAMETER(parameter_unit_one, 0U, color_program_limit_steps, "Steps that follow the record, each an Imaging_color_step with its own record and tables");
} effect_grade;

static_assert(sizeof(effect_grade) == 4U && alignof(effect_grade) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto drawn(const thread effect_grade& record, const Site at) -> float4 {
    return imaging_color_run(at.color, {at.texel(), at.extent() / at.pixel}, at.encoding, at.payload, record.count);
}
#endif
