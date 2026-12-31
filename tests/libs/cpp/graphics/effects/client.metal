#include <metal_stdlib>

#include "graphics/effects/effect.h"

#include "client.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const thread Client_reading& effect, const Site at) -> float4 { return effect.exposure * at.linear(at.color); }

static inline auto drawn(const thread Client_flood& effect, const Site) -> Lit_layer { return {float4(effect.light), float3(0.0F)}; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT(Client_reading);
INSTANTIATE_EFFECT(Client_flood);
