#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/effects/sky/lightning.h"
#include "graphics/imaging/patterns/ornament.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Bolt {
    effect_lightning_drawing record;

    auto operator()(const Site at) const -> float4 {
        const Lightning bolt{record, at.payload};
        const auto through = [&](const float across) { return Ray{float3(at.position - at.bounds.xy + float2(across, 0.0F), 1.0F), float3(0.0F, 0.0F, -1.0F)}; };
        const metal::float2x3 seen = bolt.seen(through(0.0F), through(at.pixel));
        return at.shown(bolt.over(at.linear(at.center()), at.linear(at.colors[0]).rgb * seen[0] + at.linear(at.colors[1]).rgb * seen[1]));
    }
};

struct Pattern_grid {
    imaging_ornament_picture record;

    auto operator()(const Site at) const -> float4 {
        const float4 layer = ornament_painted(record, Ornament::in(at.payload), at.texel(), [&](const uint entry) { return at.ink(entry); });
        return at.shown(source_over(at.linear(at.color), layer));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("lightning", Bolt);
INSTANTIATE_NAMED_EFFECT("image_lightning", Bolt);
INSTANTIATE_NAMED_VIEW("pattern_grid", Pattern_grid);
INSTANTIATE_VIEW(effect_population_layer);
