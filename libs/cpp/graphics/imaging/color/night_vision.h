#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/substances.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(tone) Night_sight {
    float candela PARAMETER(parameter_unit_one, 1.0e-6F, 1.0e+5F, "Luminance light 1 of the picture stands for, in candela for each square meter") USUAL(0.01F, 100.0F);
    float rods_alone PARAMETER(parameter_unit_one, 1.0e-6F, 1.0F, "Luminance below which the eye sees by its rods alone, without color") USUAL(0.005F, 0.01F);
    float cones_alone PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Luminance above which it sees by its cones alone, as by day") USUAL(3.0F, 6.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the change the picture takes");
    packed_float2 cast MEANING("Chromaticity in x and y the light of the rods is shown in");
    metal_working_gamut working MEANING("Primaries of the picture");
} Night_sight;

// --- [VALUES] --------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)
PRESET Night_sight night_sight_moonlit SOURCE("Jensen et al. 2000, Night Rendering, rods from 10^-2 to 10^0.6 cd/m2, shown at x = y = 0.25") = {
    .candela = 0.1F, .rods_alone = 0.01F, .cones_alone = 3.98F, .share = 1.0F, .cast = {0.25F, 0.25F}, .working = rec709_gamut
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto night_sight_applied(const float3 color, const Night_sight sight) -> float3 {
    const metal::float3x3 basis = transform(sight.working.to_xyz);
    const float3 light = metal::max(basis * color, 0.0F);
    const auto scotopic = [](const float3 xyz) { return xyz.y * (1.33F * (1.0F + (xyz.y + xyz.z) / metal::max(xyz.x, FLT_MIN)) - 1.68F); };
    const float rods = scotopic(light) / scotopic(basis * float3(1.0F));
    const float level = metal::log2(metal::max(light.y * sight.candela, FLT_MIN));
    const float dark = 1.0F - metal::smoothstep(metal::log2(sight.rods_alone), metal::log2(sight.cones_alone), level);
    const float3 seen = transform(sight.working.from_xyz) * (tristimulus(float2(sight.cast)) * rods);
    return metal::mix(color, seen, sight.share * dark);
}
#endif
