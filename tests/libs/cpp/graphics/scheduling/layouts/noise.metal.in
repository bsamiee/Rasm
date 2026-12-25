#include <metal_stdlib>

#include "noise.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void noise_octaves(const constant Noise& noise [[buffer(0)]], device uint& octaves [[buffer(1)]]) { octaves = noise.octaves; }
