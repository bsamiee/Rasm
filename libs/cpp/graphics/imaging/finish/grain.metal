#include "graphics/imaging/finish/grain.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return photon_noise_applied(color, position, parameters_of<Photon_noise_parameters>(step));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return grain_applied(color, position, parameters_of<Grain_parameters>(step));
}
