#pragma once

#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/glyphs.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float4 outside_clip(2.0F, 2.0F, 0.0F, 1.0F);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto clip_position(const float2 pixel, const float2 viewport) -> float4 { return float4(shading::clip_to_ndc(pixel, viewport), 0.0F, 1.0F); }
