#pragma once

#include "../structure/solids.h"
#include "../weathering/frost.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_ice {
    material_solid block;
    material_frost frost;
    STAGE
} material_ice;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_ice::operator()(const Surface_state held) const -> Surface_state { return Formed<material_ice, &material_ice::block, &material_ice::frost>{*this}(held); }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_fracture_walls material_fracture_walls_ice = {.amplitude = 0.01F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.45F};

PRESET material_ice material_ice_clear = {.block = {
    .matrix = material_medium_ice,
    .growth = {.second = {.absorption = {0.209F, 0.042F, 0.001F}, .scattering = {8.0F, 8.0F, 8.0F}, .ior = 1.3098F, .dispersion = 0.0188F}, .share = 0.15F, .skin = 0.05F, .onset = 0.04F, .clouding = 1.2F, .cloud = 0.05F, .stretch = -0.6F, .hurst = 0.6F},
    .inclusions = {{.content = 9.0e-4F, .diameter = 0.0022F, .spread = 1.2F, .depth = {0.2F, 0.9F}, .clustering = 1.8F, .cluster = 0.05F}},
    .clefts = {{.cracks = {.walls = material_fracture_walls_ice, .spacing = {0.16F, 0.22F, 0.12F}, .orientation = {0.7F, 0.45F, 0.0F}, .turn = 0.5F, .spread = 0.9F, .bend = 0.4F, .share = 0.55F, .aperture = 2.0e-4F, .aperture_spread = 0.6F, .scaling = 0.5F, .sheets = 1U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.07F, .air = 0.35F, .hackle = 0.003F, .contrast = 1.6F}},
    .faces = {{.swell = {6.0e-4F, 0.09F}, .roughness = 0.04F}, {.swell = {8.0e-4F, 0.12F}}},
    .thickness = 0.12F
}};

PRESET material_ice material_ice_cloudy = {.block = {
    .matrix = material_medium_ice,
    .growth = {.layers = {.beds = {.contrast = {0.6F, 0.0F, 0.0F, 0.0F}, .thickness = 0.004F, .variation = 0.6F, .correlation = 0.3F, .extent = 20.0F, .pinching = 0.8F, .gradation = 0.4F, .doublings = 3U}}, .second = {.absorption = {0.209F, 0.042F, 0.001F}, .scattering = {130.0F, 130.0F, 130.0F}, .ior = 1.3098F, .dispersion = 0.0188F}, .share = 0.55F, .skin = 0.012F, .onset = 0.02F, .closing = 0.5F, .clouding = 1.6F, .cloud = 0.035F, .stretch = -0.6F, .hurst = 0.6F},
    .inclusions = {{.content = 0.004F, .diameter = 7.0e-4F, .spread = 1.4F, .elongation = 5.0F, .direction = 0.6F, .disorder = 0.7F, .depth = {0.25F, 0.75F}, .clustering = 2.2F, .cluster = 0.035F}, {.content = 0.001F, .diameter = 0.0016F, .spread = 0.8F, .depth = {0.2F, 0.8F}, .clustering = 1.5F, .cluster = 0.04F, .seed = 1U}},
    .clefts = {{.cracks = {.walls = {.amplitude = 0.004F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.5F}, .spacing = {0.09F, 0.10F, 0.08F}, .orientation = {2.1F, 0.6F, 0.0F}, .turn = 0.8F, .spread = 0.9F, .bend = 0.6F, .share = 0.5F, .aperture = 1.5e-4F, .aperture_spread = 0.6F, .scaling = 0.5F, .sheets = 1U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.03F, .air = 0.4F, .hackle = 0.0016F, .contrast = 1.5F}},
    .faces = {{.swell = {8.0e-4F, 0.05F}, .roughness = 0.04F}, {.swell = {8.0e-4F, 0.05F}}},
    .thickness = 0.08F
}};

PRESET material_ice material_ice_cracked = {.block = {
    .matrix = material_medium_ice,
    .growth = {.second = {.absorption = {0.209F, 0.042F, 0.001F}, .scattering = {6.0F, 6.0F, 6.0F}, .ior = 1.3098F, .dispersion = 0.0188F}, .share = 0.15F, .skin = 0.1F, .onset = 0.2F, .clouding = 1.2F, .cloud = 0.2F, .stretch = -0.6F, .hurst = 0.6F},
    .inclusions = {{.content = 2.5e-4F, .diameter = 0.006F, .spread = 1.5F, .depth = {0.03F, 0.4F}, .clustering = 2.2F, .cluster = 0.15F}},
    .clefts = {{.cracks = {.walls = {.amplitude = 0.035F, .reach = 0.5F, .hurst = 0.8F, .ductility = 0.35F}, .spacing = {0.75F, 0.8F, 0.7F}, .orientation = {0.4F, 0.15F, 0.0F}, .turn = 0.6F, .spread = 0.8F, .bend = 0.5F, .share = 0.85F, .aperture = 0.004F, .aperture_spread = 0.8F, .scaling = 0.8F, .divisions = 7U, .division = 0.8F}, .depth = 0.35F, .air = 0.5F, .hackle = 0.008F, .contrast = 1.4F, .groove = 4.0e-4F},
        {.cracks = {.walls = material_fracture_walls_ice, .spacing = {0.2F, 0.35F, 0.2F}, .orientation = {1.9F, 0.7F, 0.0F}, .turn = 1.0F, .spread = 1.0F, .bend = 0.7F, .share = 0.4F, .aperture = 6.0e-4F, .aperture_spread = 0.8F, .scaling = 0.5F, .sheets = 2U, .ratio = 0.45F, .taper = 0.6F, .segment = 1.0F, .branches = 2U, .branch_angle = 0.6F, .branch_length = 0.6F, .seed = 1U}, .depth = 0.12F, .air = 0.3F, .hackle = 0.004F, .contrast = 1.8F}},
    .faces = {{.swell = {5.0e-4F, 0.15F}, .roughness = 0.04F}, {.swell = {0.002F, 0.3F}}},
    .thickness = 0.8F
}};

PRESET material_ice material_ice_frosted = {.block = {.matrix = material_medium_clear_glass, .faces = {material_face_floated, material_face_floated}, .thickness = 0.004F}, .frost = material_frost_window};

PRESET material_ice material_ice_glacier = {.block = {
    .matrix = material_medium_ice,
    .growth = {.layers = {.folds = {{.amplitude = 0.05F, .wavelength = 0.9F, .hinge = 2.0F, .persistence = 0.6F, .roughness = 0.4F, .octaves = 3U}}, .beds = {.contrast = {1.6F, 0.0F, 0.0F, 0.0F}, .coherence = {0.35F, 0.0F, 0.0F, 0.0F}, .thickness = 0.018F, .variation = 1.0F, .correlation = 0.3F, .extent = 40.0F, .pinching = 1.0F, .gradation = 0.35F, .doublings = 4U}, .inclination = 1.35F, .azimuth = 1.1F}, .second = {.absorption = {0.209F, 0.042F, 0.001F}, .scattering = {40.0F, 40.0F, 40.0F}, .ior = 1.3098F, .dispersion = 0.0188F}, .share = 0.19F, .clouding = 0.8F, .cloud = 0.075F, .stretch = 1.0F, .hurst = 0.6F},
    .inclusions = {{.content = 4.0e-4F, .diameter = 0.0018F, .spread = 1.0F, .elongation = 1.0F, .direction = 1.1F, .disorder = 0.2F, .depth = {0.0F, 0.04F}, .clustering = 2.0F, .cluster = 0.1F}},
    .clefts = {{.cracks = {.walls = {.amplitude = 0.012F, .reach = 0.3F, .hurst = 0.8F, .ductility = 0.5F}, .spacing = {0.35F, 0.6F, 0.4F}, .orientation = {0.3F, 0.5F, 0.0F}, .turn = 0.5F, .spread = 0.9F, .bend = 0.3F, .share = 0.5F, .aperture = 6.0e-4F, .aperture_spread = 0.8F, .scaling = 0.5F, .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.16F, .air = 0.3F, .hackle = 0.008F, .contrast = 1.6F, .groove = 8.0e-4F}},
    .faces = {material_face_scalloped, {.swell = {0.01F, 0.4F}}},
    .thickness = 1.6F
}};
