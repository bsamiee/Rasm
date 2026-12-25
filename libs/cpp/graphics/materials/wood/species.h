#pragma once

#include "surfaces.h"

// --- [VALUES] --------------------------------------------------------------------------

// --- [SPECIES]

PRESET material_log material_log_oak = {
    .tissue = {.earlywood = {0.41F, 0.255F, 0.128F, 0.4F}, .latewood = {0.45F, 0.28F, 0.14F, 0.65F}, .sapwood = {0.56F, 0.41F, 0.25F, 0.6F}, .extractive = {0.22F, 0.11F, 0.045F, 0.06F}, .ray = {0.5F, 0.33F, 0.18F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.65F, .onset = 0.25F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.3F, 1.0F, 0.06F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0026F, .variation = 0.45F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.14F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.42F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.1F, 0.055F, 0.026F, 0.4F}, .pitch = 0.00042F, .share = 0.9F, .opening = 0.00032F, .closing = 5e-05F, .zone = 0.0008F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0035F, .height = 0.02F, .width = 0.00026F, .spread = 1.0F, .length = 0.05F, .stray = 0.0018F, .reach = 0.03F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_ash = {
    .tissue = {.earlywood = {0.5F, 0.36F, 0.215F, 0.35F}, .latewood = {0.64F, 0.495F, 0.33F, 0.62F}, .sapwood = {0.66F, 0.53F, 0.37F, 1.0F}, .extractive = {0.33F, 0.2F, 0.1F, 0.0F}, .ray = {0.5F, 0.3F, 0.16F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.62F, .onset = 0.2F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.3F, 1.0F, 0.06F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0032F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.005F, .width = 0.1F, .length = 0.28F, .persistence = 0.4F, .roughness = 0.48F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.14F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.42F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.24F, 0.145F, 0.072F, 0.45F}, .pitch = 0.00036F, .share = 0.9F, .opening = 0.00027F, .closing = 5e-05F, .zone = 0.0009F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0004F, .width = 4e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0003F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_walnut = {
    .tissue = {.earlywood = {0.165F, 0.088F, 0.047F, 0.45F}, .latewood = {0.115F, 0.058F, 0.031F, 0.62F}, .sapwood = {0.52F, 0.38F, 0.24F, 0.6F}, .extractive = {0.045F, 0.024F, 0.015F, 0.16F}, .ray = {0.2F, 0.11F, 0.06F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.5F, .onset = 0.8F, .heartwood = 0.2F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.12F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.4F, 0.14F, 0.0F}, .coherence = {0.2F, 0.45F, 0.45F, 0.0F}, .thickness = 0.0034F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.005F, .width = 0.1F, .length = 0.26F, .persistence = 0.4F, .roughness = 0.48F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.12F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.42F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.035F, 0.018F, 0.011F, 0.35F}, .pitch = 0.00055F, .share = 0.55F, .opening = 0.00019F, .closing = 9e-05F, .zone = 0.0022F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0005F, .width = 4e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0003F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_maple = {
    .tissue = {.earlywood = {0.6F, 0.44F, 0.285F, 0.55F}, .latewood = {0.44F, 0.28F, 0.155F, 0.65F}, .sapwood = {0.62F, 0.46F, 0.31F, 0.8F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.45F, 0.28F, 0.15F, 0.26F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.12F, .onset = 0.2F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.6F, 1.0F, 0.05F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0028F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.36F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.42F, 0.28F, 0.16F, 0.5F}, .pitch = 0.00022F, .share = 0.5F, .opening = 7e-05F, .closing = 5e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0009F, .height = 0.0012F, .width = 7e-05F, .spread = 1.0F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_cherry = {
    .tissue = {.earlywood = {0.4F, 0.195F, 0.09F, 0.48F}, .latewood = {0.27F, 0.108F, 0.043F, 0.62F}, .sapwood = {0.58F, 0.42F, 0.26F, 0.7F}, .extractive = {0.17F, 0.055F, 0.02F, 0.05F}, .ray = {0.46F, 0.25F, 0.125F, 0.26F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.22F, .onset = 0.5F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.09F, .cloud = 0.12F},
    .rings = {.contrast = {0.5F, 1.8F, 0.07F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.003F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.005F, .width = 0.1F, .length = 0.26F, .persistence = 0.4F, .roughness = 0.46F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.08F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.36F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.24F, 0.1F, 0.042F, 0.5F}, .pitch = 0.00018F, .share = 0.6F, .opening = 6e-05F, .closing = 4e-05F, .zone = 0.002F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0009F, .height = 0.0011F, .width = 8e-05F, .spread = 1.0F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_birch = {
    .tissue = {.earlywood = {0.6F, 0.43F, 0.275F, 0.52F}, .latewood = {0.47F, 0.305F, 0.175F, 0.62F}, .sapwood = {0.62F, 0.46F, 0.31F, 0.9F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.5F, 0.33F, 0.2F, 0.28F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.12F, .onset = 0.4F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.08F, .cloud = 0.12F},
    .rings = {.contrast = {0.6F, 1.0F, 0.05F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0026F, .variation = 0.4F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.004F, .width = 0.07F, .length = 0.24F, .persistence = 0.3F, .roughness = 0.5F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.035F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.38F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.4F, 0.265F, 0.15F, 0.45F}, .pitch = 0.0004F, .share = 0.45F, .opening = 0.0001F, .closing = 7e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0005F, .width = 4e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0003F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_beech = {
    .tissue = {.earlywood = {0.52F, 0.33F, 0.195F, 0.52F}, .latewood = {0.4F, 0.225F, 0.12F, 0.65F}, .sapwood = {0.55F, 0.36F, 0.22F, 0.9F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.31F, 0.155F, 0.075F, 0.26F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.18F, .onset = 0.5F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.3F, 1.0F, 0.06F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0028F, .variation = 0.4F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.38F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.36F, 0.21F, 0.115F, 0.5F}, .pitch = 0.00015F, .share = 0.7F, .opening = 6e-05F, .closing = 4e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0016F, .height = 0.0018F, .width = 0.00013F, .spread = 0.7F, .length = 0.03F, .stray = 0.0005F, .reach = 0.012F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_pine = {
    .tissue = {.earlywood = {0.68F, 0.47F, 0.255F, 0.22F}, .latewood = {0.47F, 0.225F, 0.075F, 0.55F}, .sapwood = {0.74F, 0.56F, 0.35F, 0.9F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.5F, 0.3F, 0.16F, 0.3F}, .knot = {0.17F, 0.062F, 0.02F, 0.75F},
        .latewood_share = 0.3F, .onset = 0.3F, .heartwood = 0.09F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.0F, 0.05F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0036F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.08F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 3e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.42F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.42F, 0.2F, 0.07F, 0.6F}, .pitch = 0.006F, .share = 0.35F, .opening = 0.00018F, .closing = 0.00018F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0005F, .height = 0.0003F, .width = 2e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0002F, .reach = 0.01F},
    .branches = {.spacing = 0.45F, .count = 5U, .size = 0.12F, .spread = 0.8F, .rise = 0.35F, .lead = 0.1F, .life = 0.1F, .shed = 0.16F, .collar = 0.9F, .bark = 0.0009F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.014F, .sweep = 0.008F, .sweep_span = 0.9F, .radius = 0.17F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_spruce = {
    .tissue = {.earlywood = {0.76F, 0.6F, 0.41F, 0.22F}, .latewood = {0.6F, 0.4F, 0.22F, 0.5F}, .sapwood = {0.77F, 0.61F, 0.42F, 1.0F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.5F, 0.3F, 0.16F, 0.3F}, .knot = {0.2F, 0.09F, 0.036F, 0.75F},
        .latewood_share = 0.22F, .onset = 0.45F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.0F, 0.04F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.003F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0025F, .width = 0.08F, .length = 0.35F, .persistence = 0.4F, .roughness = 0.42F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.08F, .contrast = 0.02F, .relief = 3e-06F, .swelling = 2e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.4F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.pitch = 0.001F},
    .rays = {.pitch = 0.0005F, .height = 0.0003F, .width = 2e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0002F, .reach = 0.01F},
    .branches = {.spacing = 0.35F, .count = 5U, .size = 0.07F, .spread = 1.0F, .rise = 0.05F, .lead = 0.1F, .life = 0.07F, .shed = 0.18F, .collar = 0.8F, .bark = 0.0009F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.011F, .sweep = 0.006F, .sweep_span = 0.9F, .radius = 0.18F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_larch = {
    .tissue = {.earlywood = {0.52F, 0.29F, 0.125F, 0.27F}, .latewood = {0.27F, 0.098F, 0.033F, 0.62F}, .sapwood = {0.66F, 0.46F, 0.27F, 0.9F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.5F, 0.3F, 0.16F, 0.3F}, .knot = {0.12F, 0.04F, 0.014F, 0.8F},
        .latewood_share = 0.36F, .onset = 0.12F, .heartwood = 0.17F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.0F, 0.06F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0018F, .variation = 0.45F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.08F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 4e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.43F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.28F, 0.11F, 0.04F, 0.6F}, .pitch = 0.007F, .share = 0.3F, .opening = 0.00015F, .closing = 0.00015F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0005F, .height = 0.0003F, .width = 2e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0002F, .reach = 0.01F},
    .branches = {.spacing = 0.55F, .count = 4U, .size = 0.08F, .spread = 1.0F, .rise = 0.2F, .lead = 0.1F, .life = 0.1F, .shed = 0.2F, .collar = 0.9F, .bark = 0.0009F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.01F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.2F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_cedar = {
    .tissue = {.earlywood = {0.4F, 0.185F, 0.09F, 0.2F}, .latewood = {0.2F, 0.072F, 0.032F, 0.5F}, .sapwood = {0.66F, 0.52F, 0.36F, 0.6F}, .extractive = {0.16F, 0.055F, 0.028F, 0.12F}, .ray = {0.5F, 0.3F, 0.16F, 0.3F}, .knot = {0.08F, 0.03F, 0.014F, 0.75F},
        .latewood_share = 0.18F, .onset = 0.2F, .heartwood = 0.4F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.35F, .clouding = 0.1F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.4F, 0.14F, 0.0F}, .coherence = {0.2F, 0.5F, 0.5F, 0.0F}, .thickness = 0.0014F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 2e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.47F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.pitch = 0.001F},
    .rays = {.pitch = 0.0005F, .height = 0.0003F, .width = 2e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0002F, .reach = 0.01F},
    .branches = {.spacing = 0.9F, .count = 2U, .size = 0.07F, .spread = 0.9F, .rise = 0.1F, .lead = 0.1F, .life = 0.12F, .shed = 0.25F, .collar = 0.8F, .bark = 0.0009F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.35F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_teak = {
    .tissue = {.earlywood = {0.27F, 0.142F, 0.055F, 0.42F}, .latewood = {0.335F, 0.18F, 0.072F, 0.6F}, .sapwood = {0.56F, 0.43F, 0.27F, 0.6F}, .extractive = {0.09F, 0.042F, 0.017F, 0.1F}, .ray = {0.36F, 0.2F, 0.085F, 0.32F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.6F, .onset = 0.4F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.2F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 2.0F, 0.12F, 0.0F}, .coherence = {0.2F, 0.35F, 0.35F, 0.0F}, .thickness = 0.0036F, .variation = 0.6F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.12F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.48F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.11F, 0.055F, 0.024F, 0.35F}, .pitch = 0.0006F, .share = 0.75F, .opening = 0.00028F, .closing = 0.00013F, .zone = 0.0014F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0009F, .height = 0.0007F, .width = 7e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0005F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.3F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_mahogany = {
    .tissue = {.earlywood = {0.3F, 0.115F, 0.05F, 0.45F}, .latewood = {0.24F, 0.082F, 0.034F, 0.58F}, .sapwood = {0.56F, 0.42F, 0.28F, 0.6F}, .extractive = {0.13F, 0.038F, 0.016F, 0.08F}, .ray = {0.32F, 0.12F, 0.052F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.4F, .onset = 0.9F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.4F, 0.08F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0055F, .variation = 0.6F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.006F, .width = 0.14F, .length = 0.4F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 5U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.09F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.38F, .slope = 0.15F, .luster = 0.7F, .spiral = 0.01F, .interlock = 0.13F, .interlock_span = 0.045F},
    .vessels = {.content = {0.085F, 0.028F, 0.013F, 0.35F}, .pitch = 0.00085F, .share = 0.6F, .opening = 0.00017F, .closing = 0.00015F, .zone = 1.0F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0007F, .height = 0.0005F, .width = 6e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0005F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.45F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_sapele = {
    .tissue = {.earlywood = {0.255F, 0.085F, 0.038F, 0.5F}, .latewood = {0.19F, 0.058F, 0.026F, 0.62F}, .sapwood = {0.55F, 0.4F, 0.26F, 0.6F}, .extractive = {0.11F, 0.03F, 0.014F, 0.08F}, .ray = {0.28F, 0.095F, 0.042F, 0.28F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.4F, .onset = 0.9F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 1.6F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.2F, 0.07F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.004F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.005F, .width = 0.14F, .length = 0.4F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 5U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.05F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.35F, .slope = 0.15F, .luster = 0.8F, .spiral = 0.01F, .interlock = 0.3F, .interlock_span = 0.03F},
    .vessels = {.content = {0.075F, 0.022F, 0.011F, 0.4F}, .pitch = 0.00062F, .share = 0.6F, .opening = 0.00013F, .closing = 0.00012F, .zone = 1.0F, .spread = 0.35F, .roughness = 0.9F},
    .rays = {.pitch = 0.00055F, .height = 0.0005F, .width = 6e-05F, .spread = 0.7F, .length = 0.02F, .stray = 0.0005F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.45F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_wenge = {
    .tissue = {.earlywood = {0.105F, 0.056F, 0.028F, 0.5F}, .latewood = {0.026F, 0.0145F, 0.0095F, 0.85F}, .sapwood = {0.52F, 0.4F, 0.26F, 0.3F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.06F, 0.032F, 0.018F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.62F, .onset = 0.15F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.45F, 1.0F, 0.12F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.00095F, .variation = 0.55F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.004F, .width = 0.1F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.09F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.46F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock = 0.06F, .interlock_span = 0.05F},
    .vessels = {.content = {0.075F, 0.042F, 0.024F, 0.35F}, .pitch = 0.0016F, .share = 0.6F, .opening = 0.00026F, .closing = 0.00024F, .zone = 1.0F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0006F, .width = 5e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.35F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_ebony = {
    .tissue = {.earlywood = {0.0165F, 0.0115F, 0.0095F, 0.8F}, .latewood = {0.0095F, 0.0072F, 0.0065F, 0.9F}, .sapwood = {0.42F, 0.28F, 0.18F, 0.3F}, .extractive = {0.095F, 0.048F, 0.026F, 0.05F}, .ray = {0.014F, 0.0105F, 0.009F, 0.25F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.5F, .onset = 0.8F, .heartwood = 0.18F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 3.0F, 0.15F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.004F, .variation = 0.4F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.06F, .contrast = 0.08F, .relief = 1.5e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.27F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock = 0.08F, .interlock_span = 0.04F},
    .vessels = {.content = {0.022F, 0.015F, 0.012F, 0.5F}, .pitch = 0.0005F, .share = 0.6F, .opening = 8e-05F, .closing = 7e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0004F, .height = 0.0004F, .width = 3e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0003F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.2F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_rosewood = {
    .tissue = {.earlywood = {0.235F, 0.062F, 0.0145F, 0.6F}, .latewood = {0.03F, 0.0085F, 0.0042F, 0.8F}, .sapwood = {0.58F, 0.44F, 0.27F, 0.4F}, .extractive = {0.07F, 0.017F, 0.006F, 0.18F}, .ray = {0.2F, 0.055F, 0.015F, 0.28F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.24F, .onset = 0.35F, .heartwood = 0.19F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.12F, .cloud = 0.12F},
    .rings = {.contrast = {1.3F, 1.6F, 0.12F, 0.0F}, .coherence = {0.3F, 0.5F, 0.4F, 0.0F}, .thickness = 0.003F, .variation = 0.7F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.008F, .width = 0.075F, .length = 0.17F, .persistence = 0.25F, .roughness = 0.52F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.09F, .contrast = 0.06F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.3F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.045F, 0.012F, 0.006F, 0.4F}, .pitch = 0.0011F, .share = 0.5F, .opening = 0.0002F, .closing = 0.00016F, .zone = 1.0F, .spread = 0.5F, .roughness = 0.9F},
    .rays = {.pitch = 0.0005F, .height = 0.0004F, .width = 4e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.22F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_zebrawood = {
    .tissue = {.earlywood = {0.5F, 0.32F, 0.155F, 0.55F}, .latewood = {0.47F, 0.29F, 0.135F, 0.62F}, .sapwood = {0.62F, 0.5F, 0.33F, 0.4F}, .extractive = {0.075F, 0.036F, 0.018F, 0.24F}, .ray = {0.48F, 0.31F, 0.15F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.4F, .onset = 0.6F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 4.0F, 0.06F, 0.0F}, .coherence = {0.2F, 0.12F, 0.2F, 0.0F}, .thickness = 0.0032F, .variation = 0.7F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.004F, .width = 0.12F, .length = 0.4F, .persistence = 0.4F, .roughness = 0.42F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.09F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.38F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock = 0.12F, .interlock_span = 0.05F},
    .vessels = {.content = {0.13F, 0.068F, 0.032F, 0.35F}, .pitch = 0.0013F, .share = 0.5F, .opening = 0.00022F, .closing = 0.0002F, .zone = 1.0F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0005F, .width = 4e-05F, .spread = 0.6F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.35F, .trees = 8U, .seed = 5U,
};

// --- [FIGURE]

PRESET material_log material_log_maple_curly = {
    .tissue = {.earlywood = {0.6F, 0.44F, 0.285F, 0.55F}, .latewood = {0.44F, 0.28F, 0.155F, 0.65F}, .sapwood = {0.62F, 0.46F, 0.31F, 0.8F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.45F, 0.28F, 0.15F, 0.26F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.12F, .onset = 0.2F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 2.0F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.6F, 1.0F, 0.05F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0028F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0011F, .width = 0.05F, .length = 0.013F, .persistence = 0.12F, .roughness = 0.35F, .octaves = 2U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.33F, .slope = 0.15F, .luster = 0.9F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.42F, 0.28F, 0.16F, 0.5F}, .pitch = 0.00022F, .share = 0.5F, .opening = 7e-05F, .closing = 5e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0009F, .height = 0.0012F, .width = 7e-05F, .spread = 1.0F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_maple_quilted = {
    .tissue = {.earlywood = {0.6F, 0.44F, 0.285F, 0.55F}, .latewood = {0.44F, 0.28F, 0.155F, 0.65F}, .sapwood = {0.62F, 0.46F, 0.31F, 0.8F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.45F, 0.28F, 0.15F, 0.26F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.12F, .onset = 0.2F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 2.0F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.6F, 1.0F, 0.05F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0028F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0042F, .width = 0.03F, .length = 0.045F, .persistence = 0.05F, .roughness = 0.4F, .octaves = 2U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.33F, .slope = 0.15F, .luster = 0.9F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.42F, 0.28F, 0.16F, 0.5F}, .pitch = 0.00022F, .share = 0.5F, .opening = 7e-05F, .closing = 5e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0009F, .height = 0.0012F, .width = 7e-05F, .spread = 1.0F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .figure_angle = 1.4F,
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_maple_birdseye = {
    .tissue = {.earlywood = {0.6F, 0.44F, 0.285F, 0.55F}, .latewood = {0.44F, 0.28F, 0.155F, 0.65F}, .sapwood = {0.62F, 0.46F, 0.31F, 0.8F}, .extractive = {0.1F, 0.05F, 0.02F, 0.0F}, .ray = {0.45F, 0.28F, 0.15F, 0.26F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.12F, .onset = 0.2F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 1.6F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.6F, 1.0F, 0.05F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0028F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.0035F, .width = 0.09F, .length = 0.3F, .persistence = 0.4F, .roughness = 0.45F, .octaves = 6U},
    .figure = {.amplitude = 0.0016F, .width = 0.06F, .length = 0.05F, .persistence = 0.12F, .roughness = 0.4F, .octaves = 2U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.04F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.36F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.42F, 0.28F, 0.16F, 0.5F}, .pitch = 0.00022F, .share = 0.5F, .opening = 7e-05F, .closing = 5e-05F, .zone = 1.0F, .spread = 0.3F, .roughness = 0.9F},
    .rays = {.pitch = 0.0009F, .height = 0.0012F, .width = 7e-05F, .spread = 1.0F, .length = 0.02F, .stray = 0.0004F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.011F, .share = 0.42F, .size = 0.0042F, .depth = 0.003F, .core = 0.1F, .cluster = 0.06F, .clustering = 1.2F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_walnut_burl = {
    .tissue = {.earlywood = {0.165F, 0.088F, 0.047F, 0.45F}, .latewood = {0.115F, 0.058F, 0.031F, 0.62F}, .sapwood = {0.52F, 0.38F, 0.24F, 0.6F}, .extractive = {0.045F, 0.024F, 0.015F, 0.16F}, .ray = {0.2F, 0.11F, 0.06F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.5F, .onset = 0.8F, .heartwood = 0.2F, .boundary = 0.003F, .depth = 1.8F, .variety = 0.12F, .clouding = 0.12F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.4F, 0.14F, 0.0F}, .coherence = {0.2F, 0.45F, 0.45F, 0.0F}, .thickness = 0.0034F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.016F, .width = 0.045F, .length = 0.055F, .persistence = 0.045F, .roughness = 0.5F, .octaves = 6U},
    .figure = {.amplitude = 0.006F, .width = 0.03F, .length = 0.03F, .persistence = 0.03F, .roughness = 0.5F, .octaves = 3U},
    .fibers = {.width = 0.0007F, .length = 0.012F, .contrast = 0.06F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.33F, .slope = 0.15F, .luster = 0.9F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.035F, 0.018F, 0.011F, 0.35F}, .pitch = 0.00055F, .share = 0.55F, .opening = 0.00019F, .closing = 9e-05F, .zone = 0.0022F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0005F, .width = 4e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0003F, .reach = 0.01F},
    .branches = {.spacing = 1.5F, .count = 0U, .size = 0.12F, .spread = 1.0F, .rise = 0.5F, .life = 0.2F, .shed = 0.4F, .collar = 0.8F, .bark = 0.0008F},
    .buds = {.spacing = 0.0075F, .share = 0.35F, .size = 0.0055F, .depth = 0.0045F, .core = 0.32F, .cluster = 0.045F, .clustering = 2.0F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_walnut_crotch = {
    .tissue = {.earlywood = {0.165F, 0.088F, 0.047F, 0.45F}, .latewood = {0.115F, 0.058F, 0.031F, 0.62F}, .sapwood = {0.52F, 0.38F, 0.24F, 0.6F}, .extractive = {0.045F, 0.024F, 0.015F, 0.16F}, .ray = {0.2F, 0.11F, 0.06F, 0.3F}, .knot = {0.045F, 0.022F, 0.013F, 0.35F},
        .latewood_share = 0.5F, .onset = 0.8F, .heartwood = 0.2F, .boundary = 0.003F, .depth = 1.8F, .variety = 0.12F, .clouding = 0.12F, .cloud = 0.12F},
    .rings = {.contrast = {0.4F, 1.4F, 0.14F, 0.0F}, .coherence = {0.2F, 0.45F, 0.45F, 0.0F}, .thickness = 0.0034F, .variation = 0.5F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.005F, .width = 0.1F, .length = 0.26F, .persistence = 0.4F, .roughness = 0.48F, .octaves = 6U},
    .figure = {.amplitude = 0.0022F, .width = 0.05F, .length = 0.022F, .persistence = 0.1F, .roughness = 0.45F, .octaves = 3U},
    .fibers = {.width = 0.0007F, .length = 0.1F, .contrast = 0.06F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.33F, .slope = 0.15F, .luster = 0.9F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.035F, 0.018F, 0.011F, 0.35F}, .pitch = 0.00055F, .share = 0.55F, .opening = 0.00019F, .closing = 9e-05F, .zone = 0.0022F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0006F, .height = 0.0005F, .width = 4e-05F, .spread = 0.8F, .length = 0.02F, .stray = 0.0003F, .reach = 0.01F},
    .branches = {.spacing = 3.0F, .count = 1U, .size = 0.92F, .spread = 0.1F, .rise = 1.12F, .lead = 0.1F, .life = 9.0F, .shed = 9.0F, .collar = 0.8F, .bark = 0.0F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

PRESET material_log material_log_oak_rustic = {
    .tissue = {.earlywood = {0.41F, 0.255F, 0.128F, 0.4F}, .latewood = {0.45F, 0.28F, 0.14F, 0.65F}, .sapwood = {0.56F, 0.41F, 0.25F, 0.6F}, .extractive = {0.22F, 0.11F, 0.045F, 0.06F}, .ray = {0.5F, 0.33F, 0.18F, 0.3F}, .knot = {0.09F, 0.036F, 0.014F, 0.75F},
        .latewood_share = 0.65F, .onset = 0.25F, .heartwood = 1.0F, .boundary = 0.003F, .depth = 0.7F, .variety = 0.12F, .clouding = 0.06F, .cloud = 0.12F},
    .rings = {.contrast = {0.3F, 1.0F, 0.06F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.0F}, .thickness = 0.0026F, .variation = 0.45F, .correlation = 0.35F, .extent = 30.0F, .doublings = 6U},
    .swells = {.amplitude = 0.006F, .width = 0.09F, .length = 0.25F, .persistence = 0.3F, .roughness = 0.5F, .octaves = 6U},
    .figure = {.amplitude = 0.0008F, .width = 0.08F, .length = 0.12F, .persistence = 0.1F, .roughness = 0.5F, .octaves = 1U},
    .fibers = {.width = 0.0007F, .length = 0.14F, .contrast = 0.05F, .relief = 3e-06F, .swelling = 1e-05F, .hardness = 0.15F, .ior = 1.53F, .roughness = 0.42F, .slope = 0.15F, .luster = 0.5F, .spiral = 0.01F, .interlock_span = 0.03F},
    .vessels = {.content = {0.1F, 0.055F, 0.026F, 0.4F}, .pitch = 0.00042F, .share = 0.9F, .opening = 0.00032F, .closing = 5e-05F, .zone = 0.0008F, .spread = 0.4F, .roughness = 0.9F},
    .rays = {.pitch = 0.0035F, .height = 0.02F, .width = 0.00026F, .spread = 1.0F, .length = 0.05F, .stray = 0.0018F, .reach = 0.03F},
    .branches = {.spacing = 0.5F, .count = 1U, .size = 0.13F, .spread = 1.2F, .rise = 0.5F, .lead = 0.1F, .life = 0.14F, .shed = 0.3F, .collar = 1.1F, .bark = 0.0012F},
    .buds = {.spacing = 0.01F, .size = 0.004F, .cluster = 0.1F},
    .taper = 0.012F, .sweep = 0.01F, .sweep_span = 0.9F, .radius = 0.25F, .trees = 8U, .seed = 5U,
};

// --- [TIMBER]

PRESET material_timber material_timber_oak_floor = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_oak, .tooling = material_tooling_brushed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_oak_quarter = {.boards = material_units_plank_floor, .sawing = material_sawing_quarter, .wood = material_log_oak, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_oak_end = {.sawing = material_sawing_end, .wood = material_log_oak, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_oak_scraped = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_oak_rustic, .tooling = material_tooling_scraped, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_oak_carved = {.sawing = material_sawing_plain, .wood = material_log_oak, .tooling = material_tooling_carved, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_ash_veneer = {.sawing = material_sawing_crown_book, .wood = material_log_ash, .tooling = material_tooling_sanded, .oiling = material_oiling_hardwax};
PRESET material_timber material_timber_walnut_veneer = {.sawing = material_sawing_crown_book, .wood = material_log_walnut, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_walnut_plain = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_walnut, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_maple_plain = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_maple, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_cherry_plain = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_cherry, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_birch_rotary = {.sawing = material_sawing_rotary, .wood = material_log_birch, .tooling = material_tooling_sanded};
PRESET material_timber material_timber_beech_plain = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_beech, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_pine_boards = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_pine, .tooling = material_tooling_planed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_spruce_boards = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_spruce, .tooling = material_tooling_bandsawn, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_larch_cladding = {.boards = material_units_weathered_cladding, .sawing = material_sawing_plain, .wood = material_log_larch, .tooling = material_tooling_bandsawn, .greying = material_greying_fresh, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_larch_silvered = {.boards = material_units_weathered_cladding, .sawing = material_sawing_plain, .wood = material_log_larch, .tooling = material_tooling_bandsawn, .greying = material_greying_silver, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_cedar_boards = {.boards = material_units_plank_floor, .sawing = material_sawing_rift, .wood = material_log_cedar, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_cedar_charred = {.boards = material_units_weathered_cladding, .sawing = material_sawing_plain, .wood = material_log_cedar, .tooling = material_tooling_planed, .charring = material_charring_alligator, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_larch_charred_brushed = {.boards = material_units_weathered_cladding, .sawing = material_sawing_plain, .wood = material_log_larch, .tooling = material_tooling_brushed, .charring = material_charring_brushed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_teak_deck = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_teak, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_mahogany_quarter = {.boards = material_units_plank_floor, .sawing = material_sawing_quarter, .wood = material_log_mahogany, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_sapele_quarter = {.boards = material_units_plank_floor, .sawing = material_sawing_quarter, .wood = material_log_sapele, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_wenge_quarter = {.boards = material_units_plank_floor, .sawing = material_sawing_quarter, .wood = material_log_wenge, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_ebony_plain = {.boards = material_units_plank_floor, .sawing = material_sawing_plain, .wood = material_log_ebony, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_rosewood_veneer = {.sawing = material_sawing_crown_book, .wood = material_log_rosewood, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_zebrawood_quarter = {.boards = material_units_plank_floor, .sawing = material_sawing_quarter, .wood = material_log_zebrawood, .tooling = material_tooling_sanded, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
PRESET material_timber material_timber_maple_curly = {.sawing = material_sawing_quarter, .wood = material_log_maple_curly, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_maple_quilted = {.sawing = material_sawing_plain, .wood = material_log_maple_quilted, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_maple_birdseye = {.sawing = material_sawing_plain, .wood = material_log_maple_birdseye, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_walnut_burl = {.sawing = material_sawing_rotary, .wood = material_log_walnut_burl, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_walnut_crotch = {.sawing = material_sawing_crotch, .wood = material_log_walnut_crotch, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_oak_herringbone = {.boards = material_units_herringbone_floor, .sawing = material_sawing_plain, .wood = material_log_oak, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.018F, 0.012F, 0.008F, 0.9F}};
