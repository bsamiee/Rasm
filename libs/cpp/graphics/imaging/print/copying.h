#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "paper.h"
#include "sheet_light.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCANNER]

typedef struct Scan_debris {
    packed_float3 color MEANING("Color of dust and hair, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between specks on the glass, 0 for none");
    float size PARAMETER(parameter_unit_meter, 1.0e-6F, 0.01F, "Median diameter of a speck");
    float hair_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between hairs and fibers on the glass, 0 for none");
    float hair_length PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Length of a hair");
    float hair_width PARAMETER(parameter_unit_meter, 1.0e-6F, 0.001F, "Width of a hair");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the drifts dust gathers in, 0 for an even spread");
} Scan_debris;

typedef struct Imaging_scan {
    packed_float3 lid MEANING("Color seen past the edge of the sheet, linear Rec.709");
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    packed_float2 size MEANING("Width and height of the sheet on the glass, meters");
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet on the glass");
    float spine PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Place of a book's spine from the center of the scan");
    float gutter PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the page above the glass at the spine, 0 for a loose sheet");
    float gutter_reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.2F, "Distance from the spine over which the page comes down");
    float lamp PARAMETER(parameter_unit_meter, 1.0e-3F, 0.1F, "Height above the glass at which the lamp's light has halved");
    float lamp_lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Angle between the lamp's light and the line of sight, which shades relief along the travel") USUAL(0.5F, 0.9F);
    float lamp_return PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a mirror sends back from the far side, 1 leaving creases without shade");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the lid over the sheet's edge, which sets the width of the shadow there");
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the sheet's edge takes from the lid beside it");
    float focus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur of the lens as a share of the height above the glass");
    float drag PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of the sheet's slip along the lamp's travel");
    float sway PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of its slip to the side");
    float drag_length PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Travel of the lamp between slips");
    float streaks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of gain between sensor elements");
    float streak_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Width of a streak");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the lamp's light along its travel");
    float split PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Distance between the rows of the three colors, seen when the sheet slips");
    float black PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the scan records as black");
    float white PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light the scan records as white");
    Film_variation wipes MEANING("Smears a cloth leaves on the glass");
    Scan_debris debris;
    metal_seed_parameters seed;
} Imaging_scan;

// --- [PHOTOGRAPH]

typedef struct Page_shadow {
    packed_float2 center MEANING("Middle of the phone, hand or head over the page, meters");
    packed_float2 size MEANING("Its width and height, meters. 0 for none");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Its turn over the page");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of its corners");
    float height PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Distance from the page to it, which with the size of the lamp softens the edge");
    float darkness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's light it takes away");
} Page_shadow;

typedef struct Imaging_page_photograph {
    packed_float2 size MEANING("Width and height of the page or the open spread, meters");
    packed_float2 aim MEANING("Place on the page in the middle of the photograph, meters");
    float distance PARAMETER(parameter_unit_meter, 0.02F, 10.0F, "Distance from the lens to that place") USUAL(0.15F, 0.8F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Lean of the phone from looking straight down");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Side of the page the phone leans toward");
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the photograph around the line of sight");
    float view PARAMETER(parameter_unit_radian, 0.05F, 2.6F, "Angle the longer side of the photograph takes in") USUAL(0.6F, 1.4F);
    float focus PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Blur of the lens as a share of the distance from the plane in focus");
    float spine PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Place of the spine from the center of the spread");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.08F, "Height of the hump each page makes beside the spine, 0 for a loose sheet") USUAL(0.0F, 0.02F);
    float reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.3F, "Distance from the spine to the top of that hump") USUAL(0.01F, 0.05F);
    packed_float3 ground COLOR("Color of what the page lies on, linear Rec.709");
    Sheet_light light;
    Page_shadow shadow;
} Imaging_page_photograph;

// --- [COPIER]

typedef struct Photocopier {
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    float blur PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of the lens and the charge on the drum");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness of the original from which toner sticks. Low values print dark");
    float contrast PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Steepness of toner against charge");
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of charge a wide solid loses to its surroundings, which hollows it out");
    float starvation_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.02F, "Distance over which an edge still draws toner") USUAL(1.0e-3F, 4.0e-3F);
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of charge between toner clumps");
    float grain_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.001F, "Size of a clump") USUAL(4.0e-5F, 1.5e-4F);
    float stray_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between stray specks of toner, 0 for none");
    float stray_reach PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance from a dark edge within which toner scatters four times as thick") USUAL(0.0F, 1.0e-3F);
    float scar_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between scars on the drum, 0 for none");
    float scar_size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter of a scar");
    float drum_length PARAMETER(parameter_unit_meter, 0.01F, 1.0F, "Circumference of the drum, after which its scars repeat");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Toner left in the machine, which lowers every charge");
    Film_variation fading MEANING("Bands of an uneven supply");
    float enlargement PARAMETER(parameter_unit_one, 0.25F, 4.0F, "Scale of each copy") USUAL(0.99F, 1.01F);
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet in each copy") USUAL(-0.02F, 0.02F);
    float skew_spread PARAMETER(parameter_unit_radian, 0.0F, 0.1F, "Standard deviation of that turn from one copy to the next, as each is laid on the glass by hand") USUAL(0.0F, 0.01F);
    packed_float2 shift MEANING("Shift of the sheet in each copy, meters");
    float shift_spread PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of that shift from one copy to the next") USUAL(0.0F, 2.0e-3F);
    float open_lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness copied past the edge of the original");
    float lid_reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance past the edge over which light from the sheet still brightens an open lid") USUAL(0.0F, 0.02F);
    Scan_debris glass MEANING("Dirt on the glass, which stays in its place through a run of copies");
    metal_seed_parameters seed MEANING("The seed names the machine with its scars and dirt. The draw is one copy, with its own toner, slip and skew");
} Photocopier;

static_assert(sizeof(Scan_debris) == 36U && alignof(Scan_debris) == 4U);
static_assert(sizeof(Imaging_scan) == 164U && __builtin_offsetof(Imaging_scan, debris) == 116U);
static_assert(sizeof(Page_shadow) == 32U && sizeof(Imaging_page_photograph) == 124U && sizeof(Photocopier) == 152U);

// --- [SCANS]

PRESET Imaging_scan scan_flatbed = {
    .lid = {0.78F, 0.78F, 0.76F},
    .texel_size = 5.0e-5F,
    .size = {0.21F, 0.297F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 2.5e-3F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {.color = {0.22F, 0.2F, 0.18F}, .spacing = 0.026F, .size = 1.2e-4F, .hair_spacing = 0.13F, .hair_length = 2.5e-3F, .hair_width = 6.0e-5F, .drift = 0.04F},
    .seed = {.seed = 1}
};
PRESET Imaging_scan scan_book = {
    .lid = {0.02F, 0.02F, 0.02F},
    .texel_size = 5.0e-5F,
    .size = {0.21F, 0.297F},
    .skew = -0.008F,
    .spine = -0.105F,
    .gutter = 0.02F,
    .gutter_reach = 0.042F,
    .lamp = 0.009F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 4.0e-3F,
    .shadow = 0.7F,
    .focus = 0.06F,
    .drag_length = 0.05F,
    .streaks = 0.01F,
    .streak_width = 0.004F,
    .white = 0.92F,
    .debris = {.color = {0.22F, 0.2F, 0.18F}, .spacing = 0.02F, .size = 1.4e-4F, .hair_spacing = 0.11F, .hair_length = 2.5e-3F, .hair_width = 6.0e-5F, .drift = 0.04F},
    .seed = {.seed = 2}
};
PRESET Imaging_scan scan_dragged = {
    .lid = {0.03F, 0.03F, 0.03F},
    .texel_size = 5.0e-5F,
    .size = {0.21F, 0.297F},
    .skew = 0.03F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.8F,
    .lamp_return = 0.35F,
    .lift = 4.0e-3F,
    .shadow = 0.7F,
    .drag = 0.004F,
    .sway = 0.003F,
    .drag_length = 0.05F,
    .streaks = 0.06F,
    .streak_width = 0.006F,
    .banding = 0.05F,
    .split = 2.0e-4F,
    .black = 0.01F,
    .white = 0.95F,
    .wipes = {.amount = 0.008F, .width = 0.0025F, .length = 0.08F, .angle = 1.2F},
    .debris = {.color = {0.22F, 0.2F, 0.18F}, .spacing = 0.011F, .size = 1.6e-4F, .hair_spacing = 0.058F, .hair_length = 3.0e-3F, .hair_width = 6.0e-5F, .drift = 0.04F},
    .seed = {.seed = 3}
};

// --- [PHOTOGRAPHS]

PRESET Imaging_page_photograph page_photograph_book = {
    .size = {0.42F, 0.297F},
    .aim = {0.0F, 0.01F},
    .distance = 0.38F,
    .tilt = 0.22F,
    .turn = 1.45F,
    .roll = 0.03F,
    .view = 1.15F,
    .focus = 0.012F,
    .rise = 0.011F,
    .reach = 0.024F,
    .ground = {0.13F, 0.08F, 0.05F},
    .light = {.toward = {-1.4F, -0.5F, 1.0F}, .ambient = 0.35F, .spread = 0.12F},
    .shadow = {.center = {0.09F, 0.05F}, .size = {0.09F, 0.2F}, .turn = 0.35F, .corner = 0.03F, .height = 0.25F, .darkness = 0.85F}
};
PRESET Imaging_page_photograph page_photograph_sheet = {
    .size = {0.21F, 0.297F},
    .distance = 0.34F,
    .tilt = 0.12F,
    .turn = 1.6F,
    .roll = -0.02F,
    .view = 1.15F,
    .focus = 0.01F,
    .reach = 0.02F,
    .ground = {0.3F, 0.21F, 0.14F},
    .light = {.toward = {0.6F, -0.8F, 1.0F}, .ambient = 0.5F, .spread = 0.2F},
    .shadow = {.center = {0.0F, 0.09F}, .size = {0.075F, 0.155F}, .corner = 0.012F, .height = 0.32F, .darkness = 0.6F}
};

// --- [COPIERS]

PRESET Photocopier photocopier_office = {
    .texel_size = 5.0e-5F,
    .blur = 7.0e-5F,
    .exposure = 0.4F,
    .contrast = 5.0F,
    .starvation = 0.15F,
    .starvation_reach = 2.5e-3F,
    .grain = 0.03F,
    .grain_size = 7.0e-5F,
    .stray_spacing = 0.0026F,
    .stray_reach = 4.0e-4F,
    .scar_spacing = 0.13F,
    .scar_size = 5.0e-4F,
    .drum_length = 0.094F,
    .supply = 1.0F,
    .enlargement = 1.0F,
    .skew_spread = 1.0e-3F,
    .shift_spread = 3.0e-4F,
    .glass = {.color = {0.3F, 0.3F, 0.3F}, .spacing = 0.06F, .size = 1.6e-4F, .drift = 0.05F},
    .seed = {.seed = 1}
};
PRESET Photocopier photocopier_worn = {
    .texel_size = 5.0e-5F,
    .blur = 1.1e-4F,
    .exposure = 0.42F,
    .contrast = 9.0F,
    .starvation = 0.45F,
    .starvation_reach = 2.0e-3F,
    .grain = 0.02F,
    .grain_size = 9.0e-5F,
    .stray_spacing = 0.0011F,
    .stray_reach = 6.0e-4F,
    .scar_spacing = 0.05F,
    .scar_size = 5.0e-4F,
    .drum_length = 0.094F,
    .supply = 0.94F,
    .fading = {.amount = 0.05F, .width = 0.03F, .length = 0.2F, .angle = 1.5707964F},
    .enlargement = 1.004F,
    .skew = 0.003F,
    .skew_spread = 4.0e-3F,
    .shift = {3.0e-4F, 5.0e-4F},
    .shift_spread = 8.0e-4F,
    .open_lid = 0.8F,
    .lid_reach = 6.0e-3F,
    .glass = {.color = {0.2F, 0.2F, 0.2F}, .spacing = 0.02F, .size = 2.2e-4F, .hair_spacing = 0.12F, .hair_length = 3.0e-3F, .hair_width = 7.0e-5F, .drift = 0.05F},
    .seed = {.seed = 1}
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto softened(const metal::texture2d<float, metal::access::sample> picture, const float2 uv, const float deviation) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::nearest, metal::address::clamp_to_edge);
    constexpr float spline = 1.0F / 3.0F;
    const float variance = deviation * deviation;
    const float level = metal::min(cubic_bspline_level(variance, imaging_downsample_variance), float(picture.get_num_mip_levels() - 1U));
    const auto smoothed = [&](const float held) {
        const float2 size(texture_extent(picture, uint(held)));
        return cubic_bspline_taps([&](const float2 at, const float weight) { return picture.sample(linear, at / size, metal::level(held)) * weight; }, uv * size - 0.5F, bool2(true));
    };
    const float finer = metal::floor(level);
    const float share = variance < spline ? variance / spline : level - finer;
    const float4 near = variance < spline ? picture.sample(linear, uv, metal::level(0.0F)) : smoothed(finer);
    return share > 0.0F ? metal::mix(near, smoothed(variance < spline ? 0.0F : finer + 1.0F), share) : near;
}

static inline auto settled_debris(const Scan_debris debris, const float2 point, const float texel, const uint field) -> float {
    const float drift = debris.drift > 0.0F ? trapezoid_cdf(gradient_noise(point / debris.drift, branch(field, 13U)) / noise_deviation, float2(1.0F, 2.0F)) : 1.0F;
    const Boolean_model grains{.size = debris.size, .least = 0.25F, .falloff = 2.0F, .levels = 3U, .spacing = debris.spacing};
    const Boolean_model threads{.size = debris.hair_length, .least = 0.25F, .spacing = debris.hair_spacing};
    const float dust = debris.spacing > 0.0F ? specks(grains, point, texel, branch(field, 9U)) : 0.0F;
    const float fiber = debris.hair_spacing > 0.0F ? hairs(threads, point, texel, branch(field, 10U), debris.hair_width) : 0.0F;
    return drift * metal::max(dust, fiber);
}

static inline auto page_picture(const metal::texture2d<float, metal::access::sample> picture, const float2 uv, const float deviation) -> float4 {
    constexpr float box = 0.29F;
    const float2 past = (metal::abs(uv - 0.5F) - 0.5F) * float2(texture_extent(picture));
    const float width = metal::max(deviation, box);
    return metal::all(past < 4.0F * width) ? softened(picture, uv, deviation) * (normal_survival(past.x / width) * normal_survival(past.y / width)) : float4(0.0F);
}

#endif
