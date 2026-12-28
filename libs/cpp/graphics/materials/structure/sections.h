#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const auto width = length(length(gradient(across.without_unresolved_variance())), Dual<2>(metal::sqrt(metal::max(across.slope_variance(), 0.0F))));
    const auto low = section(across - 0.5F * width);
    const auto middle = section(across);
    const auto high = section(across + 0.5F * width);
    const auto mean = (low + 4.0F * middle + high) * (1.0F / 6.0F);
    const float change = safe_div(low.value - 2.0F * middle.value + high.value, width.value);
    return mean + hidden(across, 4.0F / 3.0F * change * change);
}

template <int Axes = 1>
static inline auto mound(const Dual<2> from, const Dual<2> breadth, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 64.0F;
    const auto spread = [&] {
        const auto width = length(breadth, pixel);
        const auto ratio = breadth / width;
        const auto kept = powr(ratio, float(Axes));
        const auto level = exp(-min(squared(from / width), faded));
        const float lost = level.value * metal::powr(M_SQRT1_2_F, float(2 - Axes)) * kept.value * (1.0F - kept.value * ratio.value * ratio.value) / (breadth.value * breadth.value);
        return level * kept + hidden(from, lost);
    };
    return breadth.value > 0.0F ? spread() : Dual<2>();
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

static inline auto rounded(const Dual<2> share, const float fullness) -> Dual<2> { return 1.0F - powr(max(1.0F - powr(share, fullness), 0.0F), 1.0F / fullness); }

#endif
