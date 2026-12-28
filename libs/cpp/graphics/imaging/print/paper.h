#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet_light.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/lobes.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Paper_limit { paper_limit_folds = 6U, paper_limit_creases = 48U } Paper_limit;

// --- [STOCK]

typedef struct Paper_stock {
    metal_sampled_spectrum reflectance MEANING("Reflectance of the bare sheet");
    packed_float3 density MEANING("Optical density of the stock's own dye in red, green and blue light, 0 for the sheet as measured");
    float scattering PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean distance light travels sideways inside the sheet") USUAL(3.0e-5F, 1.5e-4F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Standard deviation of the surface's height");
    float tooth_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.01F, "Distance between fibers, crests or wires");
    float fiber_aspect PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Length of a fiber at the surface over its width");
    float formation PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of tone from the clumping of fibers");
    float formation_size PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Size of one clump");
    float fleck_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between dark fibers and shives, 0 for none");
    float fleck_length PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Length of a dark fiber");
    float fleck_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a dark fiber takes away");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the bare sheet");
    float show_through PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the print on the back that is seen");
    float relaxation PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from a crease to where the sheet lies flat again") USUAL(0.005F, 0.08F);
} Paper_stock;

// --- [RELIEF]

typedef struct Paper_fold {
    packed_float2 through MEANING("Point on the crease from the sheet's center, meters");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the crease");
    float opening PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Angle left in the sheet after it is laid out, negative for a valley") USUAL(-0.6F, 0.6F);
    float softness PARAMETER(parameter_unit_meter, 1.0e-5F, 0.02F, "Radius of the crease") USUAL(5.0e-5F, 1.0e-3F);
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the printed layer broken off along the crease");
} Paper_fold;

typedef struct Paper_crumple {
    uint32_t creases PARAMETER(parameter_unit_one, 0.0F, 48.0F, "Times the sheet gave way while it was crushed");
    float opening PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Mean angle a crease keeps after the sheet is flattened");
    float softness PARAMETER(parameter_unit_meter, 1.0e-5F, 0.02F, "Mean radius of a crease");
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the printed layer broken off along the sharpest creases");
    uint32_t seed;
} Paper_crumple;

typedef struct Paper_waves {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height, or the height of one wrinkle");
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Distance between waves");
    float length PARAMETER(parameter_unit_meter, 1.0e-4F, 10.0F, "Length of a wave");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the waves run in");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "0 for swells, larger for narrow wrinkles with flat sheet between them");
} Paper_waves;

typedef struct Paper_flutes {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the flutes of a corrugated board, 0 for a plain sheet");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Sink of the liner between two flutes");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the flutes");
} Paper_flutes;

// --- [LOSS]

typedef struct Paper_tear {
    packed_float4 sides MEANING("Depth of the tear from the left, top, right and bottom edge, meters. 0 leaves a cut edge");
    float wander PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance between large turns of the tear");
    float core PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of the torn inner layer left bare beside the print");
} Paper_tear;

typedef struct Paper_burn {
    packed_float4 sides MEANING("Depth burned away from the left, top, right and bottom edge, meters");
    float wander PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance between tongues of the flame");
    float char_width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of the black rim");
    float scorch PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Reach of the brown behind it");
    float browning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning next to the black rim, fading to nothing at that reach");
    float tide PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the line where vapor from the fire stopped");
} Paper_burn;

typedef struct Paper_age {
    packed_float3 color MEANING("Color white paper takes after one unit of browning, linear Rec.709");
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the whole sheet by its own acid");
    float edge PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning added at the edges, where air and light reach first");
    float edge_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance over which that fades");
    float foxing_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between brown spots, 0 for none");
    float foxing_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Median diameter of a spot");
    float foxing_depth PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean browning in the middle of a spot");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet once wet");
    float stain_size PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Size of a wet patch");
    float stain_depth PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning a patch leaves inside");
    float tide PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the rim where a patch dried");
    float tide_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of a dried rim, of water and of vapor alike");
} Paper_age;

typedef struct Paper_punches {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius of a filing hole, 0 for none");
    float spacing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Distance between holes down the left edge");
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the holes from the left edge");
    uint32_t count;
} Paper_punches;

// --- [SHEET]

typedef struct Paper_sheet {
    packed_float2 size MEANING("Width and height of the whole sheet, meters");
    uint32_t fold_count;
    uint32_t seed;
    Paper_fold folds[paper_limit_folds];
    Paper_crumple crumple;
    Paper_waves swells;
    Paper_waves wrinkles;
    Paper_flutes flutes;
    Paper_tear tear;
    Paper_burn burn;
    Paper_age age;
    Paper_punches punches;
    Sheet_light light;
} Paper_sheet;

static_assert(sizeof(Paper_stock) == 132U && alignof(Paper_stock) == 4U);
static_assert(sizeof(Paper_fold) == 24U && sizeof(Paper_crumple) == 20U && sizeof(Paper_waves) == 20U && sizeof(Paper_flutes) == 12U);
static_assert(sizeof(Paper_tear) == 24U && sizeof(Paper_burn) == 36U && sizeof(Paper_age) == 56U && sizeof(Paper_punches) == 16U);
static_assert(sizeof(Paper_sheet) == 392U && alignof(Paper_sheet) == 4U && __builtin_offsetof(Paper_sheet, crumple) == 160U);

#ifdef __METAL_VERSION__

// --- [SURFACE_SAMPLING]

struct Creased_sheet {
    Dual<2> across;
    Dual<2> down;
    Dual<2> facing;
    Dual<2> height;
    float2 pull;
    float broken;
};

struct Sheet_form {
    float height;
    float2 slope;
    float2 picture;
    float inside;
    float bare;
    float browning;
    float charred;
};

#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float mark_size_spread = 0.75F;
constexpr constant float extreme_deviations = 2.3F;
#endif

// --- [SHEET_PRESETS]

PRESET Paper_sheet paper_sheet_flat = {
    .size = {0.21F, 0.297F}, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F, .tide_width = 5.0e-4F}, .light = {.toward = {-0.5F, -0.6F, 1.0F}, .ambient = 0.55F}
};

PRESET Paper_sheet paper_sheet_folded = {
    .size = {0.21F, 0.297F},
    .fold_count = 3U,
    .seed = 1U,
    .folds =
        {{.opening = 0.22F, .softness = 1.8e-4F, .wear = 0.55F},
            {.angle = 1.5707964F, .opening = -0.2F, .softness = 1.6e-4F, .wear = 0.45F},
            {.through = {0.0F, 0.07F}, .angle = 0.012F, .opening = -0.16F, .softness = 1.4e-4F, .wear = 0.3F}},
    .swells = {.height = 2.5e-4F, .width = 0.05F, .length = 0.08F, .angle = 0.4F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.25F, .edge = 0.5F, .edge_reach = 0.008F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F}
};

PRESET Paper_sheet paper_sheet_crumpled = {
    .size = {0.21F, 0.297F},
    .seed = 2U,
    .crumple = {.creases = 40U, .opening = 0.3F, .softness = 2.0e-4F, .wear = 0.5F, .seed = 5U},
    .swells = {.height = 4.0e-4F, .width = 0.04F, .length = 0.05F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.45F}
};

PRESET Paper_sheet paper_sheet_torn = {
    .size = {0.19F, 0.26F},
    .fold_count = 1U,
    .seed = 3U,
    .folds = {{.through = {0.01F, -0.02F}, .angle = 0.6F, .opening = 0.18F, .softness = 1.6e-4F, .wear = 0.6F}},
    .swells = {.height = 3.0e-4F, .width = 0.05F, .length = 0.07F},
    .tear = {.sides = {0.0F, 0.0F, 0.018F, 0.028F}, .wander = 0.06F, .core = 4.0e-3F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F}
};

PRESET Paper_sheet paper_sheet_burned = {
    .size = {0.19F, 0.26F},
    .seed = 4U,
    .swells = {.height = 5.0e-4F, .width = 0.03F, .length = 0.04F},
    .burn = {.sides = {0.022F, 0.0F, 0.0F, 0.03F}, .wander = 0.045F, .char_width = 3.0e-3F, .scorch = 0.012F, .browning = 3.2F, .tide = 1.4F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F}
};

PRESET Paper_sheet paper_sheet_aged = {
    .size = {0.2F, 0.28F},
    .fold_count = 1U,
    .seed = 5U,
    .folds = {{.opening = 0.12F, .softness = 2.0e-4F, .wear = 0.4F}},
    .swells = {.height = 3.0e-4F, .width = 0.06F, .length = 0.08F},
    .age =
        {.color = {0.93F, 0.8F, 0.5F},
            .yellowing = 0.9F,
            .edge = 1.6F,
            .edge_reach = 0.012F,
            .tide_width = 5.0e-4F,
            .foxing_spacing = 0.02F,
            .foxing_size = 9.0e-4F,
            .foxing_depth = 2.0F,
            .stain = 0.18F,
            .stain_size = 0.09F,
            .stain_depth = 0.35F,
            .tide = 1.3F},
    .punches = {.spacing = 0.08F},
    .light = {.toward = {-0.6F, -0.6F, 1.0F}, .ambient = 0.6F}
};

PRESET Paper_sheet paper_sheet_pasted = {
    .size = {0.6F, 0.85F},
    .seed = 6U,
    .swells = {.height = 1.0e-4F, .width = 0.03F, .length = 0.05F},
    .wrinkles = {.height = 1.6e-3F, .width = 0.09F, .length = 0.35F, .angle = -1.1F, .sharpness = 24.0F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.02F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.55F}
};

PRESET Paper_sheet paper_sheet_corrugated = {
    .size = {0.3F, 0.4F},
    .seed = 7U,
    .flutes = {.pitch = 7.2e-3F, .depth = 6.0e-5F, .angle = 1.5707964F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.8F, -0.5F, 0.9F}, .ambient = 0.5F}
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

static inline auto tooth_of(const thread Paper_stock& stock, const float2 point, const float texel, const uint field) -> Dual<2> {
    constexpr uint directions = 3U;
    const float seen = frequency_clamp(texel / stock.tooth_size);
    const auto strand = [&](const uint index, const Dual<2> held) {
        const metal::float2x2 frame = rotation(M_PI_F * float(index) / float(directions));
        const float2 size(stock.tooth_size * stock.fiber_aspect, stock.tooth_size);
        const float4 noise = gradient_noise<float4>(float2(frame * point / size), branch(field, index));
        return held + Dual<2>(noise.w, metal::transpose(frame) * (noise.xy / size));
    };
    return seen > 0.0F ? fold(Steps<directions>(), Dual<2>(0.0F), strand) * Dual<2>(seen / (noise_deviation * metal::sqrt(float(directions)))) : Dual<2>(0.0F);
}

static inline auto swell(const float2 point, const float2 size, const float angle, const uint field) -> Dual<2> {
    const metal::float2x2 frame = rotation(-angle);
    const float4 noise = gradient_noise<float4>(float2(frame * point / size), field) / noise_deviation;
    return {noise.w, metal::transpose(frame) * (noise.xy / size)};
}

// --- [CREASES]

[[gnu::always_inline]] static inline auto creased(const thread Creased_sheet& sheet, const Paper_fold crease, const float relaxation, const float fibers) -> Creased_sheet {
    const float2 along = bearing(crease.angle);
    const float2 normal(-along.y, along.x);
    const Dual<2> distance = (sheet.across - Dual<2>(crease.through.x)) * Dual<2>(normal.x) + (sheet.down - Dual<2>(crease.through.y)) * Dual<2>(normal.y);
    const Dual<2> apart = length(distance, Dual<2>(crease.softness));
    const Dual<2> nearest = min(abs(sheet.facing), abs(distance / length(distance, Dual<2>(0.25F * relaxation))));
    const float tilt = 0.5F * crease.opening;
    const Dual<2> ridge = exp(-apart * Dual<2>(1.0F / relaxation)) * Dual<2>(tilt * relaxation);
    const Dual<2> behind = min(distance, Dual<2>(0.0F)) * Dual<2>(-2.0F);
    const float drawn = metal::copysign(0.25F * tilt * tilt * relaxation * -expm1(-2.0F * metal::abs(distance.value) / relaxation), distance.value);
    const float2 toward = safe_normalize(distance.slope);
    const float width = crease.softness * (1.0F + metal::max(fibers, 0.0F));
    const float cracked = crease.wear * metal::exp(-0.5F * metal::pow(distance.value / width, 2.0F)) * metal::abs(sheet.facing.value);
    return {
        sheet.across + behind * Dual<2>(normal.x),
        sheet.down + behind * Dual<2>(normal.y),
        distance.value * sheet.facing.value < 0.0F ? -nearest : nearest,
        sheet.height + ridge * sheet.facing,
        sheet.pull + drawn * metal::abs(sheet.facing.value) * toward,
        1.0F - (1.0F - sheet.broken) * (1.0F - cracked)
    };
}

static inline auto crumpled(const Paper_crumple crumple, const float2 size, const uint index) -> Paper_fold {
    const float4 place = unit_draws(int4(int(index), 0, 0, 0), crumple.seed);
    const float4 shape = unit_draws(int4(int(index), 1, 0, 0), crumple.seed);
    const float strength = -metal::log(shape.x);
    return {
        packed_float2((place.xy - 0.5F) * size),
        M_PI_F * place.z,
        crumple.opening * strength * metal::copysign(1.0F, shape.y - 0.5F),
        crumple.softness * metal::exp2(2.0F * shape.z - 1.0F),
        crumple.wear * metal::saturate(strength - 1.0F)
    };
}

// --- [WAVES]

static inline auto waved(const Paper_waves waves, const float2 point, const uint field) -> Dual<2> {
    const auto drawn = [&] {
        const Dual<2> swelling = swell(point, float2(waves.length, waves.width), waves.angle, field);
        const auto wrinkle = [&] {
            const Dual<2> crest = exp(-(swelling * swelling) * Dual<2>(waves.sharpness * waves.sharpness));
            const Dual<2> envelope = saturate(swell(point, float2(waves.length), 0.0F, branch(field, 1U)) - Dual<2>(0.25F));
            return crest * envelope;
        };
        return (waves.sharpness > 0.0F ? wrinkle() : swelling) * Dual<2>(waves.height);
    };
    return waves.height > 0.0F ? drawn() : Dual<2>(0.0F);
}

static inline auto fluted(const Paper_flutes flutes, const float2 point) -> Dual<2> {
    const float2 across = float2(-metal::sin(flutes.angle), metal::cos(flutes.angle));
    const float rate = safe_div(math_tau, flutes.pitch);
    const float2 turn = bearing(metal::dot(point, across) * rate);
    return {0.5F * flutes.depth * turn.x, -0.5F * flutes.depth * rate * turn.y * across};
}

// --- [LOSS]

[[gnu::always_inline]] static inline auto edge_depths(const Paper_sheet sheet, const float2 point) -> float4 {
    const float2 half_size = 0.5F * float2(sheet.size);
    return float4(point + half_size, half_size - point);
}

static inline auto ragged_depths(const float4 reach, const float2 point, const float wander, const float texel, const uint field) -> float4 {
    constexpr float crisp = 1.15F;
    const auto depth = [&](const uint side) {
        const float along = side % 2U == 0U ? point.y : point.x;
        return reach[side] > 0.0F ? reach[side] * metal::saturate(0.5F + 0.5F / extreme_deviations * roughened(float2(along, 0.5F * wander), wander, texel, branch(field, side), crisp)) : 0.0F;
    };
    return float4(depth(0U), depth(1U), depth(2U), depth(3U));
}

static inline auto least(const float4 values) -> float { return metal::min(metal::min(values.x, values.y), metal::min(values.z, values.w)); }

static inline auto scorched(const Paper_burn burn, const float depth, const float tide_width) -> float {
    const float reach = safe_div(depth, burn.scorch, 1.0F);
    return depth >= 0.0F && reach < 1.0F ? burn.browning * (1.0F - reach) + burn.tide * tide_mark(depth - burn.scorch, tide_width) : 0.0F;
}

static inline auto charred(const Paper_burn burn, const float depth, const float strands, const float texel) -> float {
    const float width = 0.25F * burn.char_width;
    return depth >= 0.0F && width > 0.0F ? normal_survival((depth - burn.char_width) / metal::max(width, texel) + 0.5F * strands) : 0.0F;
}

static inline auto spotted(const Paper_age age, const float2 point, const float texel, const uint field) -> float {
    const float cell = age.foxing_spacing;
    const float2 at = point / cell;
    const int2 home = int2(metal::floor(at));
    return fold(Steps<9U>(), 0.0F, [&](const uint index, const float held) {
        const int2 owner = home + int2(int(index % 3U), int(index / 3U)) - 1;
        const float4 drawn = unit_draws(int4(owner, 0, 0), field);
        const float radius = metal::min(0.5F * age.foxing_size * metal::exp(mark_size_spread * normal_quantile(drawn.z)), 0.5F * cell);
        const float distance = metal::distance(at, float2(owner) + drawn.xy) * cell;
        return held - age.foxing_depth * metal::log(drawn.w) * metal::exp(-2.0F * metal::pow(distance / metal::max(radius, 0.5F * texel), 2.0F));
    });
}

static inline auto stained(const Paper_age age, const float2 point, const float texel, const uint field) -> float {
    const float level = roughened(point, age.stain_size, texel, field) - normal_quantile(1.0F - age.stain);
    return level > 0.0F ? age.stain_depth + age.tide * tide_mark(level * age.stain_size, age.tide_width) : 0.0F;
}

[[gnu::always_inline]] static inline auto sheet_form(const Paper_sheet sheet, const float relaxation, const float tooth_size, const float2 point, const float texel) -> Sheet_form {
    const uint field = branch(sheet.seed, 1U);
    const float fibers = gradient_noise(point / tooth_size, branch(field, 0U)) / noise_deviation * frequency_clamp(texel / tooth_size);
    const float strands = roughened(point, 12.0F * tooth_size, texel, branch(field, 1U));
    const float torn_strands = fibers + strands;
    const Creased_sheet flat{Dual<2>::variable(point.x, 0), Dual<2>::variable(point.y, 1), 1.0F, 0.0F, float2(0.0F), 0.0F};
    const Creased_sheet folded = fold(Steps<paper_limit_folds>(sheet.fold_count), flat, [&](const uint index, const thread Creased_sheet& held) __attribute__((always_inline)) {
        return creased(held, sheet.folds[index], relaxation, torn_strands);
    });
    const Creased_sheet crushed = fold(Steps<paper_limit_creases>(sheet.crumple.creases), folded, [&](const uint index, const thread Creased_sheet& held) __attribute__((always_inline)) {
        return creased(held, crumpled(sheet.crumple, float2(sheet.size), index), relaxation, torn_strands);
    });
    const Dual<2> height = crushed.height + waved(sheet.swells, point, branch(field, 2U)) + waved(sheet.wrinkles, point, branch(field, 3U)) + fluted(sheet.flutes, point);

    const float4 sides = edge_depths(sheet, point);
    const float4 torn(sheet.tear.sides);
    const bool tears = metal::any(torn > 0.0F);
    const float4 ripped_depths = tears ? sides - ragged_depths(torn, point, sheet.tear.wander, texel, branch(field, 4U)) : sides;
    const float4 core_depths =
        tears ? ragged_depths(metal::select(float4(0.0F), float4(2.0F * sheet.tear.core), torn > 0.0F), point, 0.3F * sheet.tear.wander, texel, branch(field, 5U)) : float4(0.0F);
    const float4 frayed = metal::select(float4(0.0F), float4(tooth_size * torn_strands), torn > 0.0F);
    const float ripped = least(ripped_depths - 0.5F * frayed);
    const float printed = least(ripped_depths - core_depths - frayed);
    const float4 fire(sheet.burn.sides);
    const bool burns = metal::any(fire > 0.0F);
    const float4 tongues =
        burns ? ragged_depths(fire, point, sheet.burn.wander, texel, branch(field, 6U)) + metal::select(float4(0.0F), float4(0.25F * sheet.burn.char_width * strands), fire > 0.0F) : float4(0.0F);
    const float2 burned(least(metal::select(float4(INFINITY), sides - tongues, fire > 0.0F)), least(sides));
    const float row = metal::clamp(metal::rint(point.y / sheet.punches.spacing + 0.5F * float(sheet.punches.count - 1U)), 0.0F, float(metal::max(sheet.punches.count, 1U) - 1U))
                      - 0.5F * float(sheet.punches.count - 1U);
    const float punched = sheet.punches.radius > 0.0F ? metal::distance(float2(sides.x, point.y), float2(sheet.punches.inset, row * sheet.punches.spacing)) - sheet.punches.radius : INFINITY;

    const Paper_age age = sheet.age;
    const float worn = crushed.broken > 0.0F ? share_below(crushed.broken, -torn_strands * M_SQRT1_2_F, texel / tooth_size) : 0.0F;
    const float browning = age.yellowing + age.edge * metal::exp(-metal::max(least(sides), 0.0F) / age.edge_reach * (1.0F + 0.25F * strands))
                           + (burns ? scorched(sheet.burn, burned.x, age.tide_width) : 0.0F) + (age.foxing_spacing > 0.0F ? spotted(age, point, texel, branch(field, 7U)) : 0.0F)
                           + (age.stain > 0.0F ? stained(age, point, texel, branch(field, 8U)) : 0.0F);
    return {
        height.value,
        height.slope,
        point + crushed.pull,
        metal::min(metal::min(ripped, punched), burns ? burned.x : INFINITY),
        metal::max(worn, shape_coverage(printed, texel)),
        browning,
        burns ? charred(sheet.burn, burned.x, strands, texel) : 0.0F
    };
}

#endif
