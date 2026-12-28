#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_value {
    packed_float4 value MEANING("Number, vector or color it gives everywhere, a single number in all four lanes");
    float least MEANING("Least value a slider offers, in its unit");
    float most MEANING("Greatest value a slider offers");
    parameter_unit unit;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_value;

static_assert(sizeof(field_value) == 28U && alignof(field_value) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] inline auto field_value::operator()(const Field_site, const Read) const -> Field_sample {
    return Field_sample(float4(value));
}

#endif
