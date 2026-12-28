#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/point_spread.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_defocus_view& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const auto radius_at = [&](const float2 place) { return record.radius * mask(site.within(place)); };
    return site.shown(defocused(record, site.position, site.bounds, site.pixel, site.reads, at.clamped_linear(), radius_at));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_diffraction_view& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const auto tap = [&](const float2 place) { return site.linear(at.sample(place)); };
    return site.shown(diffracted(record, site.position, site.items<float4>(), tap));
}

#endif
