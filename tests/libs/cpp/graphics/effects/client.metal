#include <metal_stdlib>

#include "client.h"
#include "graphics/effects/effect.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const thread Client_gain& effect, const Site at) -> float4 { return float4(effect.gain * at.color.rgb, at.color.a); }

static inline auto drawn(const thread Client_reading& effect, const Site at) -> float4 { return effect.exposure * at.linear(at.color); }

static inline auto drawn(const thread Client_flood& effect, const Site) -> Lit_layer { return {float4(effect.light), float3(0.0F)}; }

template <typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread Client_added& effect, const Site at, const Effect_mask<Read> mask) -> float4 {
    return at.color + float4(float3(effect.light * mask(at.position)), 0.0F);
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread Client_shift& effect, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    return at.tap(mask(at.site.position) * float2(effect.travel));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread Client_blur& effect, const Layer_site<Layer> at) -> float4 {
    return at.site.shown(at.soft(at.site.position, metal::float2x2(float2(effect.along), float2(effect.across))));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT(Client_gain);
INSTANTIATE_EFFECT(Client_reading);
INSTANTIATE_EFFECT(Client_flood);
INSTANTIATE_EFFECT(Client_added);
INSTANTIATE_EFFECT(Client_shift);
INSTANTIATE_EFFECT(Client_blur);
