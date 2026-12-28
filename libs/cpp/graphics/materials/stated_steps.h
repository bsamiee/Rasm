#pragma once

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/instantiation.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_stated_steps_limit = 8 };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <typename Record>
[[kernel]] void material_stated_steps(const device Record& record [[buffer(0)]], device Pattern_steps* steps [[buffer(1)]]) {
    const Record own = record;
    const auto stated = own.spacings();
    static_assert(sizeof(stated) <= material_stated_steps_limit * sizeof(Pattern_steps));
    each(Steps<material_stated_steps_limit>(), [&](const uint index) { steps[index] = index < uint(stated.size()) ? stated[index] : Pattern_steps{}; });
}

#define MATERIAL_SPACINGS(record) INSTANTIATE_KERNEL(#record "_spacings", material_stated_steps, record)

#else

#define MATERIAL_SPACINGS(record)

#endif
