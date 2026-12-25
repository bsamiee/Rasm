#pragma once

#include "films.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_flakes {
    simd_float4 color MEANING("Reflectance of a flake facing the light, linear Rec.709, and the share of the light it stops, the rest reaching the paint below");
    simd_float4 edge MEANING("Reflectance of a flake seen at 82 degrees, linear Rec.709");
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Width of a flake") USUAL(0.00001F, 0.0003F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area flakes hide");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a flake's slope from the film") USUAL(0.03F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of one flake");
    float shell PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of the clear shell around a pearl, 0 for bare metal") USUAL(0.05F, 0.7F);
    float shell_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that thickness between flakes over the mean");
    float shell_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the shell");
    uint32_t seed MEANING("Draw of the flakes");
    STAGE
} material_flakes;

typedef struct material_paint {
    material_coating primer MEANING("First coat, whose binder grips the ground");
    material_coating color MEANING("Coat that hides it");
    material_flakes flakes MEANING("Flakes floating at the top of the color");
    material_coating clear MEANING("Lacquer over them");
    STAGE
} material_paint;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_flakes::operator()(const Surface_state held) const -> Surface_state {
    const float pixel = metal::max(metal::length(held.site.dx), metal::length(held.site.dy));
    const auto scattered = [&] {
        const float count = metal::max(pixel * pixel / (size * size), 1.0F);
        const float pitch = metal::max(size, pixel);
        const Voronoi_site nearest = voronoi_nearest({Noise_point(held.site.point.xy / pitch), 1.0F, seed}, 2.0F);
        const float4 draw = unit_draws(nearest.cell, branch(seed, 1U));
        const float4 lean = normal_draws(nearest.cell, branch(seed, 2U));
        const float deviation = metal::sqrt(cover * (1.0F - cover) / count);
        const float share = count > 1.0F ? metal::saturate(cover + deviation * lean.z) : float(draw.x < cover);
        const float2 slope = tilt * metal::rsqrt(count) * lean.xy;
        auto flake = held.surface;
        flake.conductor = float4(color.rgb, 1.0F);
        flake.edge = edge.rgb;
        flake.conductor_weight = 1.0F;
        flake.roughness = roughness;
        flake.film_weight = float(shell > 0.0F);
        flake.film_thickness = shell * metal::max(1.0F + shell_spread * metal::rsqrt(count) * lean.w, 0.0F);
        flake.film_ior = shell_ior;
        const float shown = share * color.a;
        Dual<2> facing = held.height;
        facing.slope += shown * float2(metal::dot(held.site.dx.xy, slope), metal::dot(held.site.dy.xy, slope));
        facing.slope_variance += shown * tilt * tilt * (1.0F - 1.0F / count) * pixel * pixel;
        return held.replaced(flake, shown, held.constituent + 1U).with<&Surface_state::height>(facing);
    };
    return cover > 0.0F ? scattered() : held;
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return held >> primer >> color >> flakes >> clear; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [FILMS]

PRESET material_coating material_coating_lacquer = {
    .film = {
        .thickness = 0.00005F,
        .leveling = 0.004F,
        .cling = 0.6F,
        .roughness = 0.04F,
        .ior = 1.5F
    },
    .strokes = {
        .grain = {0.006F, 0.006F},
        .relief = 0.000006F
    },
    .seed = 16U
};

// --- [FLAKES]

PRESET material_flakes material_flakes_aluminum = {
    .color = {0.9F, 0.91F, 0.92F, 1.0F},
    .edge = {0.97F, 0.97F, 0.98F, 1.0F},
    .size = 0.000035F,
    .cover = 0.55F,
    .tilt = 0.09F,
    .roughness = 0.2F,
    .seed = 18U
};

PRESET material_flakes material_flakes_mica = {
    .color = {0.93F, 0.92F, 0.9F, 0.45F},
    .edge = {1.0F, 1.0F, 1.0F, 1.0F},
    .size = 0.000025F,
    .cover = 0.5F,
    .tilt = 0.12F,
    .roughness = 0.25F,
    .shell = 0.25F,
    .shell_spread = 0.12F,
    .shell_ior = 2.4F,
    .seed = 20U
};

// --- [WALLS]

PRESET material_paint material_paint_brushed = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.18F, 700000.0F}, {{0.012F, 0.012F, 0.013F}, 0.0028F, 200000.0F}, {{0.45F, 0.22F, 0.045F}, 0.0044F, 200000.0F}},
            .thickness = 0.00007F,
            .leveling = 0.0011F,
            .cling = 0.3F,
            .unevenness = 0.25F,
            .reach = 0.5F,
            .roughness = 0.5F,
            .ior = 1.5F,
            .hunger = 0.5F
        },
        .strokes = {
            .pass = {0.45F, 0.075F},
            .grain = {0.09F, 0.0016F},
            .relief = 0.0001F,
            .peaking = 0.8F,
            .direction = 1.45F,
            .swing = 0.5F,
            .feather = 0.006F,
            .bead = 0.00004F,
            .load = 0.35F
        },
        .seed = 9U
    }
};

PRESET material_paint material_paint_rolled = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.18F, 700000.0F}, {{0.012F, 0.012F, 0.013F}, 0.0019F, 200000.0F}, {{0.45F, 0.22F, 0.045F}, 0.0026F, 200000.0F}},
            .thickness = 0.00016F,
            .leveling = 0.0012F,
            .cling = 0.3F,
            .unevenness = 0.15F,
            .reach = 0.8F,
            .roughness = 0.55F,
            .ior = 1.5F,
            .hunger = 0.4F
        },
        .strokes = {
            .pass = {1.8F, 0.23F},
            .grain = {0.0055F, 0.0034F},
            .relief = 0.0006F,
            .peaking = 1.8F,
            .direction = 1.5708F,
            .swing = 0.03F,
            .feather = 0.02F,
            .bead = 0.00005F,
            .load = 0.2F
        },
        .seed = 10U
    }
};

PRESET material_paint material_paint_sprayed = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.14F, 700000.0F}, {{0.09F, 0.055F, 0.03F}, 0.1065F, 100000.0F}},
            .thickness = 0.00011F,
            .leveling = 0.0016F,
            .cling = 0.4F,
            .unevenness = 0.15F,
            .reach = 0.6F,
            .roughness = 0.5F,
            .ior = 1.5F,
            .hunger = 0.3F
        },
        .strokes = {
            .grain = {0.0028F, 0.0028F},
            .relief = 0.0003F,
            .peaking = 1.0F
        },
        .seed = 11U
    }
};

PRESET material_paint material_paint_limewash = {
    .primer = {
        .film = {
            .colorants = {{{0.87F, 0.86F, 0.82F}, 0.35F, 90000.0F}, {{0.5F, 0.06F, 0.006F}, 0.256F, 200000.0F}, {{0.45F, 0.22F, 0.045F}, 0.28F, 200000.0F}},
            .thickness = 0.00008F,
            .leveling = 0.0F,
            .cling = 0.3F,
            .unevenness = 0.4F,
            .reach = 0.5F,
            .roughness = 0.85F,
            .ior = 1.5F,
            .chalking = 0.9F
        },
        .strokes = {
            .pass = {0.5F, 0.14F},
            .grain = {0.12F, 0.0022F},
            .relief = 0.00002F,
            .direction = 1.5708F,
            .swing = 0.3F,
            .feather = 0.04F,
            .load = 0.5F
        },
        .seed = 12U
    },
    .color = {
        .film = {
            .colorants = {{{0.87F, 0.86F, 0.82F}, 0.4F, 90000.0F}, {{0.5F, 0.06F, 0.006F}, 0.11F, 200000.0F}, {{0.45F, 0.22F, 0.045F}, 0.1F, 200000.0F}},
            .thickness = 0.000011F,
            .leveling = 0.0F,
            .cling = 0.1F,
            .unevenness = 0.9F,
            .reach = 0.45F,
            .roughness = 0.85F,
            .ior = 1.5F,
            .chalking = 0.9F
        },
        .strokes = {
            .pass = {0.4F, 0.14F},
            .grain = {0.1F, 0.0025F},
            .relief = 0.00001F,
            .direction = 0.05F,
            .swing = 0.4F,
            .feather = 0.05F,
            .load = 0.8F
        },
        .seed = 13U
    }
};

// --- [FACTORY]

PRESET material_paint material_paint_powder = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.02F, 700000.0F}, {{0.012F, 0.012F, 0.013F}, 0.0189F, 200000.0F}},
            .thickness = 0.00008F,
            .leveling = 0.0012F,
            .cling = 0.5F,
            .unevenness = 0.08F,
            .reach = 0.05F,
            .roughness = 0.3F,
            .ior = 1.5F
        },
        .strokes = {
            .grain = {0.0016F, 0.0016F},
            .relief = 0.00007F,
            .peaking = -0.8F
        },
        .seed = 14U
    }
};

PRESET material_paint material_paint_powder_textured = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.02F, 700000.0F}, {{0.012F, 0.012F, 0.013F}, 0.05F, 200000.0F}},
            .thickness = 0.0001F,
            .leveling = 0.0002F,
            .cling = 0.5F,
            .unevenness = 0.08F,
            .reach = 0.05F,
            .roughness = 0.45F,
            .ior = 1.5F
        },
        .strokes = {
            .grain = {0.0009F, 0.0009F},
            .relief = 0.0001F,
            .peaking = 1.5F
        },
        .seed = 15U
    }
};

PRESET material_paint material_paint_metallic = {
    .color = {
        .film = {
            .colorants = {{{0.012F, 0.012F, 0.013F}, 0.02F, 200000.0F}, {{0.015F, 0.02F, 0.25F}, 0.05F, 60000.0F}},
            .thickness = 0.00002F,
            .leveling = 0.001F,
            .cling = 0.6F,
            .unevenness = 0.05F,
            .reach = 0.4F,
            .roughness = 0.35F,
            .ior = 1.5F
        },
        .seed = 17U
    },
    .flakes = material_flakes_aluminum,
    .clear = {
        .film = {
            .colorants = {{{0.012F, 0.03F, 0.3F}, 0.02F, 2000.0F}},
            .thickness = 0.00005F,
            .leveling = 0.004F,
            .cling = 0.6F,
            .roughness = 0.04F,
            .ior = 1.5F
        },
        .strokes = {
            .grain = {0.006F, 0.006F},
            .relief = 0.000006F
        },
        .seed = 16U
    }
};

PRESET material_paint material_paint_pearl = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.18F, 700000.0F}},
            .thickness = 0.00003F,
            .leveling = 0.001F,
            .cling = 0.6F,
            .unevenness = 0.05F,
            .reach = 0.4F,
            .roughness = 0.4F,
            .ior = 1.5F
        },
        .seed = 19U
    },
    .flakes = material_flakes_mica,
    .clear = material_coating_lacquer
};

// --- [FAILING]

PRESET material_paint material_paint_peeling_wood = {
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.18F, 700000.0F}, {{0.05F, 0.12F, 0.06F}, 0.0508F, 100000.0F}, {{0.09F, 0.055F, 0.03F}, 0.0212F, 100000.0F}},
            .thickness = 0.00035F,
            .leveling = 0.003F,
            .cling = 0.3F,
            .unevenness = 0.15F,
            .reach = 0.2F,
            .roughness = 0.5F,
            .ior = 1.5F,
            .chalking = 0.35F
        },
        .strokes = {
            .pass = {0.5F, 0.06F},
            .grain = {0.12F, 0.0016F},
            .relief = 0.00008F,
            .direction = 0.0F,
            .swing = 0.06F,
            .feather = 0.004F,
            .bead = 0.00003F,
            .load = 0.2F
        },
        .cracks = {
            .walls = {.amplitude = 0.012F, .reach = 0.15F, .hurst = 0.6F},
            .spacing = {0.1F, 0.35F, 0.0F},
            .orientation = {0.0F, 0.0F, 0.0F},
            .seed = 21U,
            .turn = 0.5F,
            .spread = 0.6F,
            .bend = 0.3F,
            .share = 0.9F,
            .aperture = 0.0009F,
            .aperture_spread = 0.6F,
            .scaling = 0.7F,
            .zone = 1.0F,
            .zoning = 0.8F,
            .divisions = 9U,
            .division = 0.9F,
            .curl = 0.002F,
            .curl_reach = 0.004F
        },
        .loss = {
            .fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.44F}, .spacing = 0.11F, .delay = 3.0F, .speed = 0.02F, .speed_spread = 1.5F, .raggedness = 0.6F, .grain = 0.066F, .seed = 22U},
            .dose = 1.6F,
            .breakage = 1.0F,
            .scatter = 0.008F
        },
        .seed = 23U
    }
};

PRESET material_paint material_paint_peeling_plaster = {
    .primer = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.12F, 700000.0F}, {{0.012F, 0.012F, 0.013F}, 0.002F, 200000.0F}, {{0.45F, 0.22F, 0.045F}, 0.03F, 200000.0F}},
            .thickness = 0.0002F,
            .leveling = 0.002F,
            .cling = 0.3F,
            .unevenness = 0.2F,
            .reach = 0.3F,
            .roughness = 0.7F,
            .ior = 1.5F,
            .chalking = 0.4F
        },
        .strokes = {
            .pass = {0.6F, 0.09F},
            .grain = {0.1F, 0.002F},
            .relief = 0.00006F,
            .direction = 1.4F,
            .swing = 0.6F,
            .feather = 0.01F,
            .load = 0.3F
        },
        .loss = {
            .fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.88F}, .spacing = 0.22F, .delay = 4.0F, .speed = 0.03F, .speed_spread = 1.5F, .raggedness = 0.9F, .grain = 0.12F, .seed = 25U},
            .dose = 1.2F,
            .breakage = 0.0F,
            .scatter = 0.004F
        },
        .seed = 24U
    },
    .color = {
        .film = {
            .colorants = {{{0.88F, 0.88F, 0.86F}, 0.18F, 700000.0F}, {{0.012F, 0.012F, 0.013F}, 0.00045F, 200000.0F}},
            .thickness = 0.00045F,
            .leveling = 0.004F,
            .cling = 0.3F,
            .unevenness = 0.15F,
            .reach = 0.4F,
            .roughness = 0.6F,
            .ior = 1.5F,
            .chalking = 0.15F
        },
        .strokes = {
            .pass = {1.4F, 0.23F},
            .grain = {0.007F, 0.004F},
            .relief = 0.0003F,
            .peaking = 1.5F,
            .direction = 1.5708F,
            .swing = 0.03F,
            .feather = 0.02F,
            .load = 0.15F
        },
        .cracks = {
            .walls = {.amplitude = 0.03F, .reach = 0.375F, .hurst = 0.6F},
            .spacing = {0.25F, 0.3F, 0.0F},
            .seed = 26U,
            .turn = 0.5F,
            .spread = 0.6F,
            .bend = 0.3F,
            .share = 0.55F,
            .aperture = 0.0004F,
            .aperture_spread = 0.6F,
            .scaling = 0.7F,
            .zone = 2.5F,
            .zoning = 0.8F,
            .divisions = 7U,
            .division = 0.9F,
            .curl = 0.0012F,
            .curl_reach = 0.006F
        },
        .loss = {
            .fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.88F}, .spacing = 0.22F, .delay = 4.0F, .speed = 0.03F, .speed_spread = 1.5F, .raggedness = 0.9F, .grain = 0.12F, .seed = 25U},
            .dose = 2.0F,
            .breakage = 0.35F,
            .scatter = 0.006F
        },
        .seed = 27U
    }
};

PRESET material_paint material_paint_peeling_steel = {
    .primer = {
        .film = {
            .colorants = {{{0.23F, 0.065F, 0.04F}, 0.2F, 300000.0F}},
            .thickness = 0.00005F,
            .leveling = 0.001F,
            .cling = 0.4F,
            .unevenness = 0.1F,
            .reach = 0.2F,
            .roughness = 0.65F,
            .ior = 1.5F
        },
        .loss = {
            .fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.56F}, .spacing = 0.14F, .delay = 8.0F, .speed = 0.012F, .speed_spread = 1.5F, .raggedness = 0.8F, .grain = 0.05F, .seed = 28U},
            .dose = 1.6F,
            .breakage = 0.0F,
            .scatter = 0.002F
        },
        .seed = 29U
    },
    .color = {
        .film = {
            .colorants = {{{0.45F, 0.22F, 0.045F}, 0.1F, 200000.0F}, {{0.05F, 0.12F, 0.06F}, 0.189F, 100000.0F}, {{0.012F, 0.012F, 0.013F}, 0.0267F, 200000.0F}},
            .thickness = 0.00018F,
            .leveling = 0.002F,
            .cling = 0.3F,
            .unevenness = 0.15F,
            .reach = 0.3F,
            .roughness = 0.42F,
            .ior = 1.5F,
            .chalking = 0.2F
        },
        .strokes = {
            .grain = {0.003F, 0.003F},
            .relief = 0.00007F,
            .peaking = 0.8F
        },
        .blisters = {
            .spacing = 0.03F,
            .share = 0.25F,
            .radius = 0.007F,
            .rise = 0.0009F,
            .burst = 0.25F
        },
        .loss = {
            .fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.56F}, .spacing = 0.14F, .delay = 8.0F, .speed = 0.012F, .speed_spread = 1.5F, .raggedness = 0.8F, .grain = 0.05F, .seed = 28U},
            .dose = 2.2F,
            .breakage = 0.0F,
            .scatter = 0.002F
        },
        .seed = 30U
    }
};

PRESET material_paint material_paint_alligatored = {
    .color = {
        .film = {
            .colorants = {{{0.09F, 0.055F, 0.03F}, 0.2F, 100000.0F}, {{0.012F, 0.012F, 0.013F}, 0.02F, 200000.0F}},
            .thickness = 0.0005F,
            .leveling = 0.004F,
            .cling = 0.4F,
            .unevenness = 0.12F,
            .reach = 0.1F,
            .roughness = 0.4F,
            .ior = 1.5F,
            .chalking = 0.2F
        },
        .strokes = {
            .pass = {0.5F, 0.06F},
            .grain = {0.12F, 0.0018F},
            .relief = 0.00006F,
            .direction = 0.0F,
            .swing = 0.1F,
            .feather = 0.004F,
            .load = 0.15F
        },
        .cracks = {
            .walls = {.amplitude = 0.0036F, .reach = 0.045F, .hurst = 0.6F},
            .spacing = {0.03F, 0.045F, 0.0F},
            .healing = 0.35F,
            .rounding = 0.03F,
            .seed = 33U,
            .turn = 0.5F,
            .spread = 0.6F,
            .bend = 0.3F,
            .share = 1.0F,
            .aperture = 0.0012F,
            .aperture_spread = 0.6F,
            .scaling = 0.7F,
            .zone = 0.3F,
            .zoning = 0.8F,
            .divisions = 7U,
            .division = 0.9F,
            .curl = 0.0F,
            .curl_reach = 0.002F
        },
        .seed = 34U
    }
};
