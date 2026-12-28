#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/grain.h"
#include "graphics/imaging/film/light_leaks.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const Light_leak record, const Site at) -> float4 {
    const auto leak = with<&Light_leak::color>(record, metal::packed_float3(float3(record.color) * at.ink(0U).rgb));
    return at.shown(leaked(at.linear(at.color), leak(leak.frame.gate(at.texel()))));
}

static inline auto drawn(const Picture_grain record, const Site at) -> float4 { return at.shown(apply_picture_grain(at.linear(at.color), uint2(metal::max(at.texel(), 0.0F)), record)); }

[[gnu::always_inline]] static inline auto film_marks(const Site at, const Film_marking marking, const film_place_code place) {
    return [marked = Film_marked{marking, place, Film_rows::after(at.payload, marking), Film_drawings{}}](const float2 point, const Film_layers layers) { return marked.worn(point, layers); };
}

[[gnu::always_inline]] static inline auto drawn(const Film_damage record, const Site at) -> float4 {
    return at.shown(damaged_picture(at.linear(at.color), at.texel(), record, film_marks(at, record.marking, film_place_code_strip)));
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const Film_gate record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const auto picture = [&](const float2 place) { return site.linear(at.clamped(site.bounds.xy + site.pixel * place)); };
    return site.shown(projected(picture, site.texel(), record, film_marks(site, record.marking, film_place_code_gate), mask(site.position)));
}

#endif
