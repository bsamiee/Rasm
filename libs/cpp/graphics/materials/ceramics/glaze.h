#pragma once

#include "../coatings/films.h"
#include "brick.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_spots {
    simd_float4 color COLOR("Color of what gathered in the spot, linear Rec.709, and the share of it that reflects as metal");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the middle of a spot stops");
    float spacing PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between the largest spots") USUAL(0.002F, 0.02F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold one");
    float radius PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius of the largest spot over the spacing");
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of the middle of the largest spot, a pit where a bubble broke below 0");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a spot over its width where the melt ran");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the melt ran in");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of glaze a spot needs before it forms");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the crystals in a spot");
    uint32_t sizes PARAMETER(parameter_unit_one, 0U, 6U, "Sizes present, each half the last");
    uint32_t seed MEANING("Draw of the spots");
    STAGE
} material_spots;

typedef struct ROLE(finish, 0.15F) material_glaze {
    material_coating melt;
    material_spots spots MEANING("Crystals that gathered where bubbles broke");
    material_spots pinholes MEANING("Bubbles that broke as the melt set");
    STAGE

#ifdef __METAL_VERSION__
    template <typename Body>
    auto over(const Surface_state held, const Body body) const -> Surface_state;
#endif
} material_glaze;

typedef struct ROLE(substance, 0.6F) material_glazed_tile {
    material_units units;
    material_matrix clay;
    material_forming forming;
    material_glaze glaze;
    material_matrix grout;
    STAGE
} material_glazed_tile;

enum { material_glazed_tile_clay = 0U, material_glazed_tile_glaze = 1U, material_glazed_tile_grout = 2U };

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_spots::operator()(const Surface_state held) const -> Surface_state {
    struct Gathered {
        float cover;
        Dual<2> rise;
    };

    const float2 down = bearing(fall);
    const Dual<2> lengthwise = plane_axis(held.stock, down);
    const Dual<2> across = plane_axis(held.stock, float2(-down.y, down.x));
    const float deep = depth > 0.0F ? metal::smoothstep(0.5F * depth, depth, held.coat.value - held.height.value) : 1.0F;
    const auto gathered = [&] {
        const Dual<2> ragged = unit_field(held.stock, spacing, 0.6F, branch(seed, 1U)) * 0.12F;
        return fold(0U, sizes, 1U, Gathered{0.0F, 0.0F}, [&](const uint size, const Gathered before) {
            const float cell = metal::ldexp(spacing, -int(size));
            const float column = metal::floor(across.value / cell);
            const float shift = unit_draws(int4(int(column), int(size), 0, 1), seed).x;
            const float row = metal::floor(lengthwise.value / (cell * stretch) + shift);
            const float4 draw = unit_draws(int4(int(column), int(row), int(size), 2), seed);
            const float extent = radius * metal::sqrt(draw.z);
            const float2 middle = 0.5F + (1.0F - 2.0F * extent) * (draw.xy - 0.5F);
            const auto drawn = [&] {
                const Dual<2> x = across * (1.0F / cell) - (column + middle.x);
                const Dual<2> y = lengthwise * (1.0F / (cell * stretch)) - (row - shift + middle.y);
                const Dual<2> distance = length(x, y) * (1.0F / extent) + ragged;
                const Dual<2> within = saturate(1.0F - distance * distance);
                return Gathered{metal::max(before.cover, coverage((distance - 1.0F) * (extent * cell), 0.25F * extent * cell).value), before.rise + within * within * (relief * metal::ldexp(1.0F, -int(size)))};
            };
            return draw.w < share * deep && extent > 0.0F ? drawn() : before;
        });
    };
    const auto crystallized = [&] {
        const Gathered found = gathered();
        auto spotted = held.surface;
        spotted.base = float4(color.rgb, 1.0F);
        spotted.conductor = float4(color.rgb, color.a);
        spotted.edge = float3(1.0F);
        spotted.roughness = roughness;
        return held.with<&Surface_state::surface>(phase_mixed(held.surface, spotted, found.cover * cover)).raised(found.rise);
    };
    return sizes > 0U ? crystallized() : held;
}

template <typename Body>
inline auto material_glaze::over(const Surface_state held, const Body body) const -> Surface_state {
    return melt.over(held, body) >> spots >> pinholes;
}

inline auto material_glaze::operator()(const Surface_state held) const -> Surface_state { return held >> melt >> spots >> pinholes; }

inline auto material_glazed_tile::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit unit = units.laid(held);
    const auto fired = [&] {
        const Surface_state piece = unit.state.with<&Surface_state::site, &Surface_state::constituent>(unit.state.stock, uint(material_glazed_tile_clay));
        return glaze.over(piece, [&](const Surface_state at) { return at >> clay >> forming; }).with<&Surface_state::site>(held.site);
    };
    const auto grouted = [&] { return unit.bed.with<&Surface_state::constituent>(uint(material_glazed_tile_grout)) >> grout; };
    return unit.state.height.value - held.height.value > unit.joint.value + glaze.melt.film.thickness + forming.swell ? fired() : unit.filled(fired(), grouted());
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [BODIES]

PRESET material_matrix material_clay_porcelain = {.color = {0.78F, 0.76F, 0.71F, 0.01F}, .relief = 0.00006F, .pitch = 0.02F, .persistence = 0.5F, .skin = 1.0F, .mottle = 0.01F, .patch = 0.05F, .roughness = 0.6F, .seed = 1U};
PRESET material_matrix material_clay_stoneware = {.color = {0.4F, 0.29F, 0.185F, 0.04F},
    .sand = {.pale = {0.55F, 0.45F, 0.33F, 0.35F}, .dark = {0.2F, 0.12F, 0.07F, 0.7F}, .size = 0.0007F, .share = 0.12F, .proud = 0.15F, .sieves = 2U},
    .grit = {.pale = {0.12F, 0.05F, 0.025F, 0.9F}, .dark = {0.03F, 0.014F, 0.008F, 0.6F}, .size = 0.0014F, .share = 0.008F, .proud = 0.05F, .sieves = 3U},
    .relief = 0.0002F, .pitch = 0.02F, .persistence = 0.55F, .skin = 1.0F, .mottle = 0.06F, .patch = 0.04F, .roughness = 0.75F, .seed = 1U};
PRESET material_matrix material_grout_pale = {.color = {0.5F, 0.47F, 0.42F, 0.3F},
    .sand = {.pale = {0.62F, 0.58F, 0.5F, 0.6F}, .dark = {0.3F, 0.27F, 0.23F, 0.85F}, .size = 0.0005F, .share = 0.4F, .proud = 0.3F, .sieves = 2U},
    .relief = 0.0002F, .pitch = 0.01F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.08F, .patch = 0.04F, .roughness = 0.9F, .seed = 4U};

PRESET material_forming material_forming_pressed_tile = {.swell = 0.00005F, .reach = 0.06F, .seed = 2U};
PRESET material_forming material_forming_chiseled = {.pores = {.dark = {0.0F, 0.0F, 0.0F, 0.9F}, .size = 0.003F, .share = 0.012F, .proud = -0.5F, .sieves = 3U}, .swell = 0.0007F, .reach = 0.035F, .seed = 2U};

// --- [LAYOUTS]

PRESET material_units material_units_wall_tile = {.cell = material_cell_stack,
    .module = {0.125F, 0.125F},
    .cut = {1.0F, 1.0F, 1.0F, 0.0F},
    .tolerance = {.shift = {0.0002F, 0.0002F}, .size = {0.0002F, 0.0002F}, .tilt = {0.0015F, 0.0015F}, .turn = 0.0008F, .thickness = 0.0002F},
    .edge = {.width = 0.0014F, .depth = 0.0008F, .fullness = 2.0F, .corner = 0.0006F},
    .joint = {.width = {0.002F, 0.002F}, .recess = 0.0012F, .hollow = 0.0003F, .fullness = 2.0F, .feather = 2.0F},
    .turns = 4U,
    .seed = 5U};
PRESET material_units material_units_finger_tile = {.cell = material_cell_stack,
    .module = {0.0833F, 0.3571F},
    .cut = {1.0F, 1.0F, 1.0F, 0.0F},
    .tolerance = {.shift = {0.0003F, 0.0003F}, .size = {0.0003F, 0.0003F}, .tilt = {0.004F, 0.0015F}, .turn = 0.001F, .thickness = 0.0004F, .wander = 0.0001F, .reach = 0.05F},
    .edge = {.width = 0.002F, .depth = 0.001F, .fullness = 2.0F, .corner = 0.001F},
    .joint = {.width = {0.003F, 0.003F}, .recess = 0.0012F, .hollow = 0.0004F, .fullness = 2.0F, .feather = 2.0F},
    .turns = 2U,
    .seed = 6U};
PRESET material_units material_units_zellige = {.cell = material_cell_stack,
    .module = {0.101F, 0.101F},
    .cut = {1.0F, 1.0F, 1.0F, 0.0F},
    .tolerance = {.shift = {0.0004F, 0.0004F}, .size = {0.0006F, 0.0006F}, .tilt = {0.012F, 0.012F}, .turn = 0.005F, .thickness = 0.0008F, .wander = 0.0004F, .reach = 0.03F},
    .edge = {.width = 0.0012F, .depth = 0.0006F, .fullness = 1.4F, .corner = 0.0008F, .breakage = 0.22F, .break_size = 0.005F, .break_slope = 0.25F, .break_jag = 0.4F, .break_halvings = 3U},
    .joint = {.width = {0.0014F, 0.0014F}, .recess = 0.0008F, .fullness = 2.0F, .feather = 1.0F},
    .turns = 4U,
    .seed = 7U};

// --- [SPOTS]

PRESET material_spots material_spots_oil = {.color = {0.36F, 0.33F, 0.3F, 0.55F}, .cover = 0.85F, .spacing = 0.0065F, .share = 0.8F, .radius = 0.42F, .relief = -0.00004F, .stretch = 1.0F, .depth = 0.0009F, .roughness = 0.28F, .sizes = 4U, .seed = 47U};
PRESET material_spots material_spots_hare_fur = {.color = {0.3F, 0.13F, 0.045F, 0.15F}, .cover = 0.7F, .spacing = 0.0022F, .share = 0.85F, .radius = 0.4F, .relief = -0.00001F, .stretch = 18.0F, .fall = 1.5708F, .depth = 0.0006F, .roughness = 0.3F, .sizes = 3U, .seed = 49U};
PRESET material_spots material_spots_pinholes = {.color = {0.24F, 0.1F, 0.06F, 0.0F}, .cover = 0.8F, .spacing = 0.016F, .share = 0.35F, .radius = 0.05F, .relief = -0.0002F, .stretch = 1.0F, .roughness = 0.6F, .sizes = 3U, .seed = 55U};

// --- [GLAZES]

PRESET material_glaze material_glaze_clear = {
    .melt = {.film = {.thickness = 0.0003F, .leveling = 0.006F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.03F, .batch = 0.06F, .drainage = 0.002F, .roughness = 0.05F, .ior = 1.52F}, .seed = 41U},
    .pinholes = {.color = {0.2F, 0.17F, 0.13F, 0.0F}, .cover = 0.6F, .spacing = 0.05F, .share = 0.12F, .radius = 0.004F, .relief = -0.0001F, .stretch = 1.0F, .roughness = 0.5F, .sizes = 1U, .seed = 42U}};
PRESET material_glaze material_glaze_celadon = {
    .melt = {.film = {.colorants = {{{0.21F, 0.36F, 0.27F}, 1.0F, 900.0F}}, .thickness = 0.0008F, .leveling = 0.012F, .cling = 0.2F, .unevenness = 0.16F, .reach = 0.05F, .batch = 0.18F, .drainage = 0.0045F, .roughness = 0.07F, .ior = 1.52F}, .seed = 43U},
    .pinholes = {.color = {0.3F, 0.25F, 0.18F, 0.0F}, .cover = 0.5F, .spacing = 0.03F, .share = 0.2F, .radius = 0.008F, .relief = -0.00015F, .stretch = 1.0F, .roughness = 0.4F, .sizes = 2U, .seed = 44U}};
PRESET material_glaze material_glaze_reactive = {
    .melt = {.film = {.colorants = {{{0.88F, 0.88F, 0.86F}, 0.05F, 700000.0F}, {{0.01F, 0.09F, 0.11F}, 0.022F, 80000.0F}, {{0.012F, 0.012F, 0.013F}, 0.0047F, 200000.0F}}, .thickness = 0.000045F, .leveling = 0.006F, .cling = 0.4F, .unevenness = 0.2F, .reach = 0.09F, .batch = 0.3F, .drainage = 0.002F, .roughness = 0.12F, .ior = 1.52F}, .seed = 45U}};
PRESET material_glaze material_glaze_tenmoku_oil_spot = {
    .melt = {.film = {.colorants = {{{0.022F, 0.0065F, 0.004F}, 1.0F, 1500.0F}}, .thickness = 0.0011F, .leveling = 0.012F, .cling = 0.12F, .unevenness = 0.15F, .reach = 0.04F, .batch = 0.1F, .drainage = 0.005F, .roughness = 0.08F, .ior = 1.56F}, .seed = 46U},
    .spots = material_spots_oil};
PRESET material_glaze material_glaze_hare_fur = {
    .melt = {.film = {.colorants = {{{0.03F, 0.009F, 0.005F}, 1.0F, 1500.0F}}, .thickness = 0.001F, .leveling = 0.012F, .cling = 0.12F, .unevenness = 0.2F, .reach = 0.05F, .batch = 0.1F, .drainage = 0.006F, .roughness = 0.1F, .ior = 1.56F}, .seed = 48U},
    .spots = material_spots_hare_fur};
PRESET material_glaze material_glaze_crackle = {
    .melt = {.film = {.colorants = {{{0.6F, 0.62F, 0.52F}, 1.0F, 1500.0F}}, .thickness = 0.0009F, .leveling = 0.012F, .cling = 0.3F, .unevenness = 0.1F, .reach = 0.05F, .batch = 0.08F, .drainage = 0.003F, .roughness = 0.09F, .ior = 1.52F},
        .cracks = {.filling = {.body = {.color = {0.035F, 0.022F, 0.013F, 1.0F}, .roughness = 0.6F, .ior = 1.5F}, .opacity = 1.0F},
            .walls = {.amplitude = 0.0016F, .reach = 0.03F, .hurst = 0.75F, .ductility = 0.6F},
            .spacing = {0.09F, 0.09F, 0.0F},
            .turn = 1.3F,
            .spread = 0.6F,
            .bend = 0.7F,
            .share = 1.0F,
            .aperture = 0.00042F,
            .aperture_spread = 0.35F,
            .scaling = 0.9F,
            .zone = 0.06F,
            .zoning = 0.4F,
            .divisions = 9U,
            .division = 0.93F,
            .seed = 50U},
        .seed = 51U}};
PRESET material_glaze material_glaze_crawled = {
    .melt = {.film = {.colorants = {{{0.8F, 0.79F, 0.73F}, 0.3F, 90000.0F}}, .thickness = 0.0009F, .leveling = 0.01F, .cling = 0.5F, .unevenness = 0.1F, .reach = 0.03F, .drainage = 0.002F, .roughness = 0.38F, .ior = 1.5F},
        .loss = {.fronts = {.preference = {.seam = 0.6F, .reach = 0.01F, .clustering = 0.5F, .cluster = 0.05F}, .spacing = 0.009F, .delay = 1.5F, .speed = 0.0016F, .speed_spread = 1.0F, .raggedness = 0.25F, .grain = 0.008F, .seed = 52U}, .dose = 2.2F, .rolling = 0.0012F},
        .seed = 53U}};
PRESET material_glaze material_glaze_zellige = {
    .melt = {.film = {.colorants = {{{0.88F, 0.88F, 0.86F}, 0.02F, 700000.0F}, {{0.008F, 0.1F, 0.075F}, 0.05F, 80000.0F}}, .thickness = 0.00012F, .leveling = 0.008F, .cling = 0.2F, .unevenness = 0.45F, .reach = 0.045F, .batch = 0.4F, .drainage = 0.0025F, .roughness = 0.07F, .ior = 1.54F}, .seed = 54U},
    .pinholes = material_spots_pinholes};

// --- [TILES]

PRESET material_glazed_tile material_glazed_tile_clear = {.units = material_units_wall_tile, .clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_clear, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_celadon = {.units = material_units_wall_tile, .clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_celadon, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_reactive = {.units = material_units_finger_tile, .clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_reactive, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_tenmoku = {.units = material_units_wall_tile, .clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_tenmoku_oil_spot, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_hare_fur = {.units = material_units_wall_tile, .clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_hare_fur, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_crackle = {.units = material_units_wall_tile, .clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_crackle, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_crawled = {.units = material_units_wall_tile, .clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_crawled, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_zellige = {.units = material_units_zellige, .clay = material_clay_terracotta, .forming = material_forming_chiseled, .glaze = material_glaze_zellige, .grout = material_grout_pale};
