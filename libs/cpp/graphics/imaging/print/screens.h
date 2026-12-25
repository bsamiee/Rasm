#pragma once

#include "../../shading/fields.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "../../shading/gradient_noise.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum Print_limit { print_limit_plates = 8U, print_limit_reach = 4U, print_limit_footprint = 16U } Print_limit;

typedef enum Diffusion_tile { diffusion_tile_side = 32U, diffusion_tile_apron = 16U, diffusion_tile_span = diffusion_tile_side + 2U * diffusion_tile_apron } Diffusion_tile;

typedef enum Screen_tile { screen_tile_side = 128U } Screen_tile;

#ifdef __METAL_VERSION__
constexpr constant float meters_per_inch = 0.0254F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [THRESHOLD_TILES]

typedef struct Screen_spot {
    metal_spot_function_code shape MEANING("Outline of a dot as it grows");
    float joining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cosine order, whose dots meet as a checkerboard at half tone");
    float elongation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of the cosine order, from square dots at 0 through chains to lines at 1");
} Screen_spot;

typedef struct Screen_grain {
    float dot PARAMETER(parameter_unit_one, 0.5F, 16.0F, "Diameter of one grain in texels of the threshold tile") USUAL(1.0F, 4.0F);
    float spacing PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Reach over which grains repel, in grain diameters") USUAL(1.5F, 3.0F);
    float elongation PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Length of a grain over its width");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of long grains");
    uint32_t seed;
} Screen_grain;

// --- [PLATES]

typedef struct Print_screen {
    float ruling PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Repeats of the threshold tile or raster along an inch, 0 for a plate cut by hand") USUAL(30.0F, 200.0F);
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the rows of dots");
    packed_float2 phase MEANING("Shift of the screen in tiles");
    float least_dot PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Smallest dot and hole the plate holds as a share of a cell. Lighter tones keep the size and drop whole dots");
    float curvature PARAMETER(parameter_unit_per_meter, -1000.0F, 1000.0F, "Bend of the rows, 0 for straight ones. Large values close them into rings");
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Shift of a row from the darkest tone to the lightest, which engraves form into lines");
    float tool PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the knife or gouge that rounds a hand-cut edge");
    metal_spot_function_code dot MEANING("Outline of a dot where no threshold tile is given");
} Print_screen;

typedef struct Plate_diffusion {
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Random part of the threshold, which breaks up worms") USUAL(0.0F, 0.4F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Pull of a printed dot on its neighbors, which joins single dots into grains");
    uint32_t seed;
    int32_t first_column MEANING("Dot of the whole sheet the first texel holds. Whole tiles apart, two windows diffuse alike");
    int32_t first_row;
} Plate_diffusion;

typedef struct Print_raster {
    packed_float2 resolution MEANING("Addressable dots along an inch, across and down the sheet");
    float dot PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the mark one dot leaves");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for the square elements of a thermal head, 1 for pins, drops and beams");
    float coalescence PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance over which touching marks run together");
    float dropout PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of elements across the head that no longer print");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of a mark from its place");
    uint32_t band PARAMETER(parameter_unit_one, 0.0F, 512.0F, "Rows one pass of the head prints");
    float banding PARAMETER(parameter_unit_meter, -0.001F, 0.001F, "Error of the sheet's advance between passes");
    float texel_size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of sheet one pixel shows");
    uint32_t seed;
    packed_float2 corner MEANING("Place on the sheet of the picture's first corner, meters, for a print rendered in windows");
    int32_t first_column MEANING("Dot of the whole sheet the raster's first texel holds");
    int32_t first_row;
} Print_raster;

static_assert(sizeof(Screen_spot) == 12U && alignof(Screen_spot) == 4U);
static_assert(sizeof(Screen_grain) == 20U && alignof(Screen_grain) == 4U);
static_assert(sizeof(Print_screen) == 36U && alignof(Print_screen) == 4U);
static_assert(sizeof(Plate_diffusion) == 20U && alignof(Plate_diffusion) == 4U);
static_assert(sizeof(Print_raster) == 60U && alignof(Print_raster) == 4U);
static_assert(__builtin_offsetof(Print_screen, phase) == 8U && __builtin_offsetof(Print_screen, dot) == 32U);
static_assert(__builtin_offsetof(Print_raster, band) == 28U && __builtin_offsetof(Print_raster, seed) == 40U);

// --- [SCREENS]

PRESET Screen_spot screen_spot_euclidean = {.shape = metal_spot_function_code_round, .joining = 1.0F};
PRESET Screen_spot screen_spot_chain = {.shape = metal_spot_function_code_ellipse, .joining = 1.0F, .elongation = 0.3F};
PRESET Screen_spot screen_spot_round = {.shape = metal_spot_function_code_round};
PRESET Screen_spot screen_spot_engraved = {.shape = metal_spot_function_code_line};

PRESET Screen_grain screen_grain_stochastic = {.dot = 1.6F, .spacing = 1.8F, .elongation = 1.0F, .seed = 1U};
PRESET Screen_grain screen_grain_mezzotint = {.dot = 3.0F, .spacing = 2.4F, .elongation = 2.5F, .angle = 0.7853982F, .seed = 2U};

// --- [RASTERS]

PRESET Print_raster print_raster_risograph = {.resolution = {300.0F, 300.0F}, .dot = 1.0E-4F, .roundness = 1.0F, .coalescence = 2.0E-5F, .texel_size = 5.0E-5F, .seed = 3U};
PRESET Print_raster print_raster_thermal = {.resolution = {203.0F, 203.0F}, .dot = 1.25E-4F, .roundness = 0.35F, .coalescence = 1.0E-5F, .dropout = 0.004F, .texel_size = 5.0E-5F, .seed = 4U};
PRESET Print_raster print_raster_facsimile = {.resolution = {204.0F, 98.0F}, .dot = 2.4E-4F, .roundness = 0.2F, .dropout = 0.002F, .texel_size = 5.0E-5F, .seed = 5U};
PRESET Print_raster print_raster_dot_matrix = {.resolution = {120.0F, 72.0F}, .dot = 3.2E-4F, .roundness = 1.0F, .coalescence = 2.0E-5F, .wander = 1.2E-5F, .band = 8U, .banding = 5.0E-5F, .texel_size = 5.0E-5F, .seed = 6U};

#ifdef __METAL_VERSION__

struct Plate_tone {
    float level;
    float2 slope;
};

struct Sheet_window {
    float2 center;
    float2 extent;

    auto operator()(const float2 place) const -> float2 { return (place - center) / extent + 0.5F; }

    auto place(const uint2 position, const float texel) const -> float2 { return shading::sample_position(position) * texel - 0.5F * extent + center; }
};

struct Screen_place {
    float2 cell;
    float2 along;
    float2 across;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

static inline auto screen_place(const Print_screen screen, const float2 point, const Plate_tone tone) -> Screen_place {
    const float2 turn = bearing(screen.angle);
    const float2 local(metal::dot(point, turn), wedge(turn, point));
    const float2 spoke(screen.curvature * local.x, 1.0F - screen.curvature * local.y);
    const float radius = metal::length(spoke);
    const float2 heading = safe_div(spoke, float2(radius), float2(0.0F, 1.0F));
    const float across = (2.0F * local.y - screen.curvature * metal::length_squared(local)) / (radius + 1.0F) + screen.relief * (0.5F - tone.level);
    const float along = screen.curvature == 0.0F ? local.x : metal::precise::atan2(spoke.x, spoke.y) / screen.curvature;
    const float frequency = screen.ruling / meters_per_inch;
    const metal::float2x2 frame = rotation(turn);
    return {float2(along, across) * frequency + float2(screen.phase),
        frame * heading.yx * safe_div(frequency, radius),
        (frame * float2(-heading.x, heading.y) - screen.relief * tone.slope) * frequency};
}

// --- [EDGES]

static inline auto drawn_order(const metal_spot_function_code dot, const float2 cell) -> float3 {
    constexpr float reach = 0x1p-7F;
    const auto order = [&](const float2 at) { return spot_threshold(dot, at); };
    return float3(order(cell), central_difference(order, cell, reach) / (2.0F * reach));
}

static inline auto dot_perimeter(const float tone) -> float {
    const float share = metal::min(tone, 1.0F - tone);
    return 2.0F * metal::sqrt(M_PI_F * metal::max(share, 0.0F));
}

static inline auto screen_resolved(const float cells_per_texel) -> float { return 1.0F - metal::smoothstep(0.25F, 0.5F, cells_per_texel); }

static inline auto held_tone(const Print_screen screen, const float2 cell, const float tone, const uint field) -> float {
    const bool dark = tone > 0.5F;
    const float share = dark ? 1.0F - tone : tone;
    const auto thinned = [&] {
        const float2 owner = dark ? metal::rint(cell) : metal::floor(cell);
        const float kept = unit_draws(int4(int2(owner), int(dark), 0), field).x * screen.least_dot < share ? screen.least_dot : 0.0F;
        return dark ? 1.0F - kept : kept;
    };
    return share < screen.least_dot ? thinned() : tone;
}

template <typename Threshold>
static inline auto screened_edge(const Print_screen screen, const Threshold threshold, const float2 point, const Plate_tone tone, const float texel, const uint field) -> float {
    const float cells = screen.ruling / meters_per_inch * texel;
    const float resolved = screen_resolved(cells);
    const float mean = 0.5F - tone.level;
    const auto edge = [&] {
        const Screen_place place = screen_place(screen, point, tone);
        const float pitch = 1.0F / cells;
        const float held = held_tone(screen, place.cell, tone.level, field);
        const float3 order = threshold(place.cell);
        const float slope = metal::length(order.y * place.along + order.z * place.across) * texel;
        const float distance = metal::clamp(safe_div(order.x - held, slope, metal::copysign(pitch, order.x - held)), -pitch, pitch);
        return held <= 0.0F ? pitch : held >= 1.0F ? -pitch : distance;
    };
    const auto cut = [&] {
        const float reach = metal::max(screen.tool / texel, 0.5F);
        return mean / metal::max(metal::length(tone.slope) * texel, metal::max(metal::abs(mean) / reach, FLT_MIN));
    };
    return cells <= 0.0F ? cut() : resolved > 0.0F ? metal::mix(mean, edge(), resolved) : mean;
}

static inline auto screened_coverage(const Print_screen screen, const float edge, const float inside, const float gained, const float texel, const float band) -> float {
    const float cells = screen.ruling / meters_per_inch * texel;
    const float tone = 0.5F - edge;
    const float mean = metal::saturate(tone + gained / texel * cells * dot_perimeter(metal::saturate(tone)));
    return metal::mix(mean, field_coverage(inside, band), screen_resolved(cells));
}

// --- [MARKS]

static inline auto raster_pitch(const Print_raster raster) -> float2 { return meters_per_inch / float2(raster.resolution); }

template <typename Printed>
static inline auto marks_edge(const Print_raster raster, const float2 point, const uint2 extent, const Printed printed) -> float4 {
    const float2 pitch = raster_pitch(raster);
    const float radius = 0.5F * raster.dot;
    const float round = raster.roundness * radius;
    const float2 needed = metal::ceil((radius + raster.coalescence + raster.wander) / pitch);
    const int2 reach = int2(metal::select(float2(0.0F), metal::min(needed, float(print_limit_reach)), needed > 0.0F));
    const int2 home = int2(metal::floor(point / pitch));
    const int2 side = 2 * reach + 1;
    const auto nearer = [&](const uint index, const float4 held) {
        const int2 at = home + int2(int(index) % side.x, int(index) / side.x) - reach;
        const int2 held_at = at - int2(raster.first_column, raster.first_row);
        const auto marked = [&] {
            const float2 drawn = raster.wander > 0.0F ? raster.wander * normal_draws(int4(at, 0, 0), raster.seed).xy : float2(0.0F);
            const float pass = raster.band > 0U ? raster.banding * 2.0F * metal::fract(0.5F * metal::floor(float(at.y) / float(raster.band))) : 0.0F;
            const bool works = raster.dropout == 0.0F || unit_draws(int4(at.x, 0, 1, 0), raster.seed).x >= raster.dropout;
            const float2 center = (float2(at) + 0.5F) * pitch + drawn + float2(0.0F, pass);
            const float2 offset = point - center;
            const float distance = rounded_box(float2(radius), round)(offset.x, offset.y).distance;
            const float4 on = printed(uint2(held_at));
            const auto joined = [&](const float before, const float share) { return share > 0.5F && works ? raster.coalescence > 0.0F ? smooth_minimum(before, distance, raster.coalescence) : metal::min(before, distance) : before; };
            return float4(joined(held.x, on.x), joined(held.y, on.y), joined(held.z, on.z), joined(held.w, on.w));
        };
        return metal::all(held_at >= 0 && uint2(held_at) < extent) ? marked() : held;
    };
    return fold(Steps<(2U * print_limit_reach + 1U) * (2U * print_limit_reach + 1U)>(uint(side.x * side.y)), float4(metal::max(pitch.x, pitch.y)), nearer);
}

#endif
