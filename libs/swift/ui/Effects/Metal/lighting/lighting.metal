#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/layers/indirect_light.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Indirect_light {
    effect_indirect_light record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 base = at.site.linear(at.center());
        const auto matter = [&](const float2 offset) { return record.matter(at.site.linear(at.tap(offset)), 1.0F, 0.0F, base.a); };
        return at.site.shown(record.joined(base, indirect_light_around(record, at.site.draw(), matter), 0.0F));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("indirect_light", Indirect_light);
INSTANTIATE_NAMED_EFFECT("image_indirect_light", Indirect_light);
